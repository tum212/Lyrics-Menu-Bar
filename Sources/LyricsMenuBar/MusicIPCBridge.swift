import AppKit
import CLyricsCore
import CoreGraphics
import Foundation
import os

// MARK: - Cached YouTube / YouTube Music oEmbed Metadata Resolver (Uses Rust native-tls Pool)

private struct YouTubeOEmbedInfo: Sendable {
    let rawTitle: String
    let rawAuthor: String
    let title: String
    let artist: String
    let artworkURL: String?
}

private final class YouTubeOEmbedResolver: @unchecked Sendable {
    static let shared = YouTubeOEmbedResolver()

    private let lock = NSLock()
    private var cache: [String: YouTubeOEmbedInfo] = [:]
    private var failedUntil: [String: Date] = [:]

    func resolveSync(videoID: String) -> YouTubeOEmbedInfo? {
        lock.lock()
        if let hit = cache[videoID] {
            lock.unlock()
            return hit
        }
        if let until = failedUntil[videoID], Date() < until {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let endpoint = "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(videoID)&format=json"
        let buf = endpoint.withCString { lyrics_core_download_bytes($0, 4) }
        guard let ptr = buf.data, buf.len > 2 else {
            if buf.data != nil { lyrics_core_free_bytes(buf) }
            lock.lock()
            failedUntil[videoID] = Date().addingTimeInterval(30.0)
            lock.unlock()
            return nil
        }
        let data = Data(bytes: ptr, count: buf.len)
        lyrics_core_free_bytes(buf)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawTitle = json["title"] as? String, !rawTitle.isEmpty else {
            lock.lock()
            failedUntil[videoID] = Date().addingTimeInterval(30.0)
            lock.unlock()
            return nil
        }
        let rawAuthor = (json["author_name"] as? String) ?? ""
        let thumb = json["thumbnail_url"] as? String

        var resolvedTitle = WebMusicDomainParser.cleanTrackDecorators(rawTitle)
        var resolvedArtist = WebMusicDomainParser.cleanArtistDecorators(rawAuthor)
        if let dash = rawTitle.range(of: " - ") {
            let left = WebMusicDomainParser.cleanArtistDecorators(String(rawTitle[..<dash.lowerBound]))
            let right = WebMusicDomainParser.cleanTrackDecorators(String(rawTitle[dash.upperBound...]))
            if !left.isEmpty && !right.isEmpty {
                resolvedArtist = left
                resolvedTitle = right
            }
        }

        let info = YouTubeOEmbedInfo(
            rawTitle: rawTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            rawAuthor: WebMusicDomainParser.cleanArtistDecorators(rawAuthor),
            title: resolvedTitle,
            artist: resolvedArtist,
            artworkURL: (thumb?.isEmpty == false) ? thumb : nil
        )
        lock.lock()
        if cache.count >= 120 { cache.removeAll(keepingCapacity: true) }
        cache[videoID] = info
        failedUntil.removeValue(forKey: videoID)
        lock.unlock()
        return info
    }
}

// MARK: - Stable Browser Tab Handle & Playback Snapshot

public struct BrowserTabHandle: Equatable, Sendable {
    public let canonicalBundleID: String
    public let runningBundleID: String
    public let windowID: Int
    public let tabIndex: Int
    public let url: String
    public let isSafari: Bool
}

private struct PlayerSnapshot: Sendable {
    let track: TrackModel
    let position: Double
    let isPlaying: Bool
    let priority: Int
    let layerRank: Int // 3 = Native/LocalAPI, 2 = BrowserJS/MediaRemote, 1 = Title+Audio Fallback
    let browserTab: BrowserTabHandle?
}

// MARK: - Single Dedicated Serial AppleScript Executor (Zero Concurrent NSAppleScript!)

private final class OSAScriptExecutor: @unchecked Sendable {
    static let shared = OSAScriptExecutor()

    private let queue = DispatchQueue(label: "com.lyricsmenubar.ipc.osa", qos: .utility)
    private var compiledScripts: [String: NSAppleScript] = [:]
    private var deniedUntil: [String: Date] = [:]
    /// Short 8s timed backoff (NEVER permanently locks out Safari/Chrome after user enables JS!)
    private var jsBlockedUntil: [String: Date] = [:]

    func clearDenial(for bundleID: String) {
        queue.async {
            self.deniedUntil.removeValue(forKey: bundleID)
            self.jsBlockedUntil.removeValue(forKey: bundleID)
        }
    }

    func clearAllJSBackoffs() {
        queue.async {
            self.jsBlockedUntil.removeAll()
        }
    }

    func executeSync(key: String? = nil, source: String, bundleID: String? = nil) -> NSAppleEventDescriptor? {
        queue.sync {
            executeLocked(key: key, source: source, bundleID: bundleID)
        }
    }

    func executeAsync(key: String? = nil, source: String, bundleID: String? = nil) async -> NSAppleEventDescriptor? {
        await withCheckedContinuation { continuation in
            queue.async {
                let res = self.executeLocked(key: key, source: source, bundleID: bundleID)
                continuation.resume(returning: res)
            }
        }
    }

    func runBlockAsync<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func executeLocked(key: String?, source: String, bundleID: String?) -> NSAppleEventDescriptor? {
        if let bid = bundleID, let until = deniedUntil[bid], Date() < until {
            return nil
        }

        let script: NSAppleScript
        if let key, let cached = compiledScripts[key] {
            script = cached
        } else {
            guard let created = NSAppleScript(source: source) else { return nil }
            var compileErr: NSDictionary?
            created.compileAndReturnError(&compileErr)
            if compileErr != nil {
                return nil
            }
            if let key {
                compiledScripts[key] = created
            }
            script = created
        }

        var error: NSDictionary?
        let output = script.executeAndReturnError(&error)
        if let error {
            let errNum = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            if errNum == -1743, let bid = bundleID {
                deniedUntil[bid] = Date().addingTimeInterval(12.0)
            }
            return nil
        }
        if let bid = bundleID {
            deniedUntil.removeValue(forKey: bid)
        }
        return output
    }

    private func isJSBlockedLocked(for bundleID: String) -> Bool {
        if let until = jsBlockedUntil[bundleID] {
            return Date() < until
        }
        return false
    }

    private func markJSBlockedLocked(for bundleID: String) {
        jsBlockedUntil[bundleID] = Date().addingTimeInterval(8.0)
    }

    private func clearJSBlockedLocked(for bundleID: String) {
        jsBlockedUntil.removeValue(forKey: bundleID)
    }

    // MARK: - Native Player Pollers (Called on `queue`)

    func pollSpotifyLocked() -> (snapshot: PlayerSnapshot?, isNotRunning: Bool) {
        let src = """
        if application id "com.spotify.client" is running then
            tell application id "com.spotify.client"
                set pState to player state as string
                if pState is "stopped" then return "STOPPED"
                set trackName to name of current track
                set trackArtist to artist of current track
                set trackAlbum to album of current track
                set trackId to id of current track
                set trackDuration to duration of current track
                try
                    set trackArtworkURL to artwork url of current track
                on error
                    set trackArtworkURL to ""
                end try
                set playerPosition to player position
                return {trackName, trackArtist, trackAlbum, trackId, trackDuration, trackArtworkURL, pState, playerPosition}
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
        guard let output = executeLocked(key: "poll_spotify", source: src, bundleID: "com.spotify.client") else {
            return (nil, false)
        }
        if output.stringValue == "NOT_RUNNING" { return (nil, true) }
        if output.stringValue == "STOPPED" { return (nil, false) }
        guard output.numberOfItems >= 8 else { return (nil, false) }

        let name = output.atIndex(1)?.stringValue ?? ""
        let artist = output.atIndex(2)?.stringValue ?? ""
        let album = output.atIndex(3)?.stringValue ?? ""
        let id = output.atIndex(4)?.stringValue ?? ""
        let durRaw = output.atIndex(5)?.doubleValue ?? Double(output.atIndex(5)?.int32Value ?? 0)
        let duration = durRaw / 1000.0
        let artworkURL = output.atIndex(6)?.stringValue ?? ""
        let state = (output.atIndex(7)?.stringValue ?? "").lowercased()
        let position = output.atIndex(8)?.doubleValue ?? 0.0
        guard !name.isEmpty else { return (nil, false) }

        let caps: PlayerCapabilities = duration > 0 ? .fullNative : [.exactClock, .canControlPlayback]
        let track = TrackModel(
            id: id.isEmpty ? "spotify:\(name)-\(artist)" : id,
            name: name,
            artist: artist,
            album: album,
            artworkURL: artworkURL.isEmpty ? nil : artworkURL,
            duration: duration,
            sourceID: "com.spotify.client",
            sourceDisplayName: "Spotify",
            audioBundleID: "com.spotify.client",
            capabilities: caps,
            clockMode: .exact,
            playbackRate: 1.0,
            isStrictMusicSource: true
        )
        return (PlayerSnapshot(track: track, position: position, isPlaying: state == "playing", priority: 100, layerRank: 3, browserTab: nil), false)
    }

    func pollAppleMusicLocked() -> (snapshot: PlayerSnapshot?, isNotRunning: Bool) {
        let src = """
        if application id "com.apple.Music" is running then
            tell application id "com.apple.Music"
                try
                    set pState to player state as string
                    if pState is not "stopped" then
                        set t to current track
                        set tName to name of t
                        set tArtist to artist of t
                        set tAlbum to album of t
                        try
                            set tId to persistent ID of t
                        on error
                            set tId to ""
                        end try
                        set tDur to duration of t
                        try
                            set tPos to player position
                        on error
                            set tPos to 0
                        end try
                        return {tName, tArtist, tAlbum, tId, tDur, tPos, pState}
                    else
                        return "STOPPED"
                    end if
                on error
                    return "NOT_PLAYING"
                end try
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
        guard let output = executeLocked(key: "poll_apple_music", source: src, bundleID: "com.apple.Music") else {
            return (nil, false)
        }
        if output.stringValue == "NOT_RUNNING" { return (nil, true) }
        if output.stringValue == "STOPPED" || output.stringValue == "NOT_PLAYING" { return (nil, false) }
        guard output.numberOfItems >= 7 else { return (nil, false) }

        let name = output.atIndex(1)?.stringValue ?? ""
        let artist = output.atIndex(2)?.stringValue ?? ""
        let album = output.atIndex(3)?.stringValue ?? ""
        let persistentId = output.atIndex(4)?.stringValue ?? ""
        let duration = output.atIndex(5)?.doubleValue ?? 0.0
        let position = output.atIndex(6)?.doubleValue ?? 0.0
        let state = (output.atIndex(7)?.stringValue ?? "").lowercased()
        guard !name.isEmpty else { return (nil, false) }

        let caps: PlayerCapabilities = duration > 0 ? .fullNative : [.exactClock, .canControlPlayback]
        let track = TrackModel(
            id: persistentId.isEmpty ? "apple:\(name)-\(artist)" : persistentId,
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            sourceID: "com.apple.Music",
            sourceDisplayName: "Apple Music",
            audioBundleID: "com.apple.Music",
            capabilities: caps,
            clockMode: .exact,
            playbackRate: 1.0,
            isStrictMusicSource: true
        )
        return (PlayerSnapshot(track: track, position: position, isPlaying: state == "playing", priority: 98, layerRank: 3, browserTab: nil), false)
    }

    func pollSwinsianLocked() -> (snapshot: PlayerSnapshot?, isNotRunning: Bool) {
        let src = """
        if application id "com.swinsian.Swinsian" is running then
            tell application id "com.swinsian.Swinsian"
                try
                    set pState to player state as string
                    if pState is "stopped" then return "STOPPED"
                    set t to current track
                    set tName to name of t
                    set tArtist to artist of t
                    set tAlbum to album of t
                    set tDur to duration of t
                    set tPos to player position
                    return {tName, tArtist, tAlbum, tDur, tPos, pState}
                on error
                    return "STOPPED"
                end try
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
        guard let output = executeLocked(key: "poll_swinsian", source: src, bundleID: "com.swinsian.Swinsian") else {
            return (nil, false)
        }
        if output.stringValue == "NOT_RUNNING" { return (nil, true) }
        if output.stringValue == "STOPPED" { return (nil, false) }
        guard output.numberOfItems >= 6 else { return (nil, false) }
        let name = output.atIndex(1)?.stringValue ?? ""
        let artist = output.atIndex(2)?.stringValue ?? ""
        let album = output.atIndex(3)?.stringValue ?? ""
        let duration = output.atIndex(4)?.doubleValue ?? 0.0
        let position = output.atIndex(5)?.doubleValue ?? 0.0
        let state = (output.atIndex(6)?.stringValue ?? "").lowercased()
        guard !name.isEmpty else { return (nil, false) }

        let track = TrackModel(
            id: "swinsian:\(name)-\(artist)",
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            sourceID: "com.swinsian.Swinsian",
            sourceDisplayName: "Swinsian",
            audioBundleID: "com.swinsian.Swinsian",
            capabilities: .fullNative,
            clockMode: .exact
        )
        return (PlayerSnapshot(track: track, position: position, isPlaying: state == "playing", priority: 94, layerRank: 3, browserTab: nil), false)
    }

    func pollVOXLocked() -> (snapshot: PlayerSnapshot?, isNotRunning: Bool) {
        let src = """
        if application id "com.coppertino.Vox" is running then
            tell application id "com.coppertino.Vox"
                try
                    set pState to player state
                    set tName to track
                    set tArtist to artist
                    set tAlbum to album
                    set tDur to total time
                    set tPos to current time
                    return {tName, tArtist, tAlbum, tDur, tPos, pState}
                on error
                    return "STOPPED"
                end try
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
        guard let output = executeLocked(key: "poll_vox", source: src, bundleID: "com.coppertino.Vox") else {
            return (nil, false)
        }
        if output.stringValue == "NOT_RUNNING" { return (nil, true) }
        if output.stringValue == "STOPPED" { return (nil, false) }
        guard output.numberOfItems >= 6 else { return (nil, false) }
        let name = output.atIndex(1)?.stringValue ?? ""
        let artist = output.atIndex(2)?.stringValue ?? ""
        let album = output.atIndex(3)?.stringValue ?? ""
        let duration = output.atIndex(4)?.doubleValue ?? 0.0
        let position = output.atIndex(5)?.doubleValue ?? 0.0
        let isPlaying = (output.atIndex(6)?.int32Value ?? 0) == 1
        guard !name.isEmpty else { return (nil, false) }

        let track = TrackModel(
            id: "vox:\(name)-\(artist)",
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            sourceID: "com.coppertino.Vox",
            sourceDisplayName: "VOX",
            audioBundleID: "com.coppertino.Vox",
            capabilities: .fullNative,
            clockMode: .exact
        )
        return (PlayerSnapshot(track: track, position: position, isPlaying: isPlaying, priority: 92, layerRank: 3, browserTab: nil), false)
    }

    func pollVLCLocked() -> (snapshot: PlayerSnapshot?, isNotRunning: Bool) {
        let src = """
        if application id "org.videolan.vlc" is running then
            tell application id "org.videolan.vlc"
                try
                    set isP to playing
                    set tName to name of current item
                    set tDur to duration of current item
                    set tPos to current time
                    return {tName, tDur, tPos, isP}
                on error
                    return "STOPPED"
                end try
            end tell
        else
            return "NOT_RUNNING"
        end if
        """
        guard let output = executeLocked(key: "poll_vlc", source: src, bundleID: "org.videolan.vlc") else {
            return (nil, false)
        }
        if output.stringValue == "NOT_RUNNING" { return (nil, true) }
        if output.stringValue == "STOPPED" { return (nil, false) }
        guard output.numberOfItems >= 4 else { return (nil, false) }
        let rawName = output.atIndex(1)?.stringValue ?? ""
        let duration = output.atIndex(2)?.doubleValue ?? 0.0
        let position = output.atIndex(3)?.doubleValue ?? 0.0
        let isPlaying = output.atIndex(4)?.booleanValue ?? false
        guard !rawName.isEmpty else { return (nil, false) }

        let knownMediaExts: Set<String> = [
            "mp3", "m4a", "flac", "wav", "aiff", "aif", "ogg", "opus", "aac",
            "wma", "alac", "mp4", "mkv", "mov", "webm", "avi", "m4v", "ts", "wmv"
        ]
        let pathExt = (rawName as NSString).pathExtension.lowercased()
        let cleanedFile = knownMediaExts.contains(pathExt) ? (rawName as NSString).deletingPathExtension : rawName
        let parsed = WebMusicDomainParser.parseTitle(cleanedFile, appDisplayName: "VLC")
        let trackName = parsed?.trackName ?? cleanedFile
        let artistName = parsed?.artistName ?? ""
        let caps: PlayerCapabilities = duration > 0 ? .fullNative : [.exactClock, .canControlPlayback]

        let track = TrackModel(
            id: "vlc:\(trackName)-\(artistName)",
            name: trackName,
            artist: artistName,
            album: "",
            duration: duration,
            sourceID: "org.videolan.vlc",
            sourceDisplayName: "VLC",
            audioBundleID: "org.videolan.vlc",
            capabilities: caps,
            clockMode: .exact
        )
        return (PlayerSnapshot(track: track, position: position, isPlaying: isPlaying, priority: 76, layerRank: 3, browserTab: nil), false)
    }

    // MARK: - Layer 2/3: Multi-Tab Browser Poller + Universal Web Player JS Engine

    private struct RawBrowserTab {
        let winID: Int
        let tabIndex: Int
        let url: String
        let title: String
        let service: String
        let match: WebMusicMatch?
        let isActiveTab: Bool
        let isDedicatedMusicDomain: Bool
    }

    private static func isDedicatedMusicURL(_ urlString: String) -> Bool {
        guard let host = URLComponents(string: urlString)?.host?.lowercased() else { return false }
        let dedicated = [
            "music.youtube.com",
            "open.spotify.com",
            "music.apple.com",
            "soundcloud.com",
            "listen.tidal.com",
            "tidal.com",
            "deezer.com",
            "play.qobuz.com",
            "qobuz.com",
            "music.amazon.",
            "bandcamp.com"
        ]
        return dedicated.contains { host == $0 || host.hasSuffix(".\($0)") || host.contains($0) }
    }

    private struct BrowserJSState {
        let title: String
        let artist: String
        let album: String
        let artworkURL: String
        let position: Double
        let duration: Double
        let playbackRate: Double
        let paused: Bool
        let muted: Bool
        let isAd: Bool
        let isLive: Bool
        let isTransitioning: Bool
        let hasMediaElement: Bool
        let canSeek: Bool
        let nonMusicCategory: Bool
        let ccActive: Bool
        let hasCaptions: Bool
        let captionURL: String
        let captionLang: String
        let liveCaptionText: String
    }

    /// Unified JS probe covering YouTube (#movie_player + ad/SPA/genre), YTM, Spotify Web, Apple Music (MusicKit + Shadow DOM), SoundCloud, TIDAL Web, Deezer.
    private static let universalProbeJS: String = """
    (function(){try{
      function findMedia(root){
        var list=[];
        if(!root) return list;
        var els=root.querySelectorAll('video,audio');
        for(var i=0;i<els.length;i++) list.push(els[i]);
        if(list.length>0) return list;
        var all=root.querySelectorAll('*');
        for(var j=0;j<all.length;j++){if(all[j].shadowRoot) list=list.concat(findMedia(all[j].shadowRoot));}
        return list;
      }
      function parseClock(s){
        if(!s) return -1;
        var parts=String(s).trim().replace(/^-/,'').split(':').map(Number);
        if(parts.some(isNaN)) return -1;
        if(parts.length===2) return parts[0]*60+parts[1];
        if(parts.length===3) return parts[0]*3600+parts[1]*60+parts[2];
        return -1;
      }
      function pickBestArtwork(list){
        if(!list||!list.length) return '';
        var best='', bestScore=-1;
        for(var i=0;i<list.length;i++){
          var it=list[i];
          var src=(it&&typeof it.src==='string')?it.src.trim():'';
          var low=src.toLowerCase();
          if(low.indexOf('https://')!==0&&low.indexOf('http://')!==0) continue;
          var score=1;
          if(it.sizes&&typeof it.sizes==='string'){
            var sp=it.sizes.toLowerCase().split('x');
            if(sp.length===2){
              var w=parseInt(sp[0],10), h=parseInt(sp[1],10);
              if(isFinite(w)&&isFinite(h)&&w>0&&h>0){
                var sq=(Math.abs(w-h)<=Math.max(w,h)*0.12)?1.35:1.0;
                score=w*h*sq;
              }
            }
          } else {
            score=10+i;
          }
          if(score>=bestScore){bestScore=score; best=src;}
        }
        return best;
      }
      var host=location.hostname.toLowerCase();
      var ms=navigator.mediaSession&&navigator.mediaSession.metadata;
      var t=ms&&ms.title?ms.title:'', a=ms&&ms.artist?ms.artist:'', al=ms&&ms.album?ms.album:'';
      var art=ms&&ms.artwork?pickBestArtwork(ms.artwork):'';
      var p=-1, d=0, r=1, pa=true, mu=false, ad=false, lv=false, tr=false, hm=false, cs=false, nm=false;
      var cco=false, hcc=false, ccu='', ccl='', cct='';

      if(host.indexOf('youtube.com')!==-1){
        var mp=document.getElementById('movie_player');
        if(mp){
          ad=mp.classList.contains('ad-showing')||mp.classList.contains('ad-interrupting')||!!document.querySelector('.ytp-ad-player-overlay,.ytp-ad-player-overlay-layout');
          if(typeof mp.getCurrentTime==='function'){
            p=Number(mp.getCurrentTime()); d=Number(mp.getDuration());
            r=typeof mp.getPlaybackRate==='function'?Number(mp.getPlaybackRate()):1;
            var st=typeof mp.getPlayerState==='function'?Number(mp.getPlayerState()):-1;
            pa=(st!==1 && st!==3);
            mu=typeof mp.isMuted==='function'?!!mp.isMuted():false;
            hm=true; cs=(isFinite(d)&&d>0&&!ad);
            var vd=typeof mp.getVideoData==='function'?mp.getVideoData():null;
            if(vd){
              lv=!!vd.isLive; if(lv) cs=false;
              if(host.indexOf('music.youtube.com')===-1){
                var urlV=new URLSearchParams(location.search).get('v');
                if(urlV && vd.video_id && vd.video_id!==urlV) tr=true;
              }
            }
          }
          try{
            var ccBtn=document.querySelector('.ytp-subtitles-button');
            cco=!!(ccBtn && ccBtn.getAttribute('aria-pressed')==='true');
            var activeTrk=typeof mp.getOption==='function'?mp.getOption('captions','track'):null;
            if(activeTrk && activeTrk.languageCode){
              ccl=String(activeTrk.languageCode);
              if(activeTrk.translationLanguage && activeTrk.translationLanguage.languageCode){
                ccl=String(activeTrk.translationLanguage.languageCode);
              }
            }
            var pr=typeof mp.getPlayerResponse==='function'?mp.getPlayerResponse():null;
            var cts=pr&&pr.captions&&pr.captions.playerCaptionsTracklistRenderer&&pr.captions.playerCaptionsTracklistRenderer.captionTracks;
            if(cts&&cts.length){
              hcc=true;
              var chosen=null;
              if(activeTrk && activeTrk.vssId){
                for(var ci=0;ci<cts.length;ci++){if(cts[ci].vssId===activeTrk.vssId){chosen=cts[ci];break;}}
              }
              if(!chosen && activeTrk && activeTrk.languageCode){
                for(var ci2=0;ci2<cts.length;ci2++){if(cts[ci2].languageCode===activeTrk.languageCode){chosen=cts[ci2];break;}}
              }
              if(!chosen) chosen=cts[0];
              if(chosen && chosen.baseUrl){
                ccu=String(chosen.baseUrl);
                if(activeTrk && activeTrk.translationLanguage && activeTrk.translationLanguage.languageCode && ccu.indexOf('tlang=')===-1){
                  ccu=ccu+'&tlang='+encodeURIComponent(String(activeTrk.translationLanguage.languageCode));
                }
                if(!ccl && chosen.languageCode) ccl=String(chosen.languageCode);
              }
            }
            if(cco){
              var segNodes=document.querySelectorAll('.ytp-caption-segment');
              if(segNodes&&segNodes.length){
                var parts=[];
                for(var si=0;si<segNodes.length;si++){
                  var stxt=String(segNodes[si].textContent||'').trim();
                  if(stxt) parts.push(stxt);
                }
                cct=parts.join(' ');
              }
            }
          }catch(e){}
        }
        if(host.indexOf('music.youtube.com')===-1){
          var gMeta=document.querySelector('meta[itemprop="genre"]');
          var g=gMeta?String(gMeta.content||''):'';
          var hasMC=!!document.querySelector('#below ytd-horizontal-card-list-renderer,#below a[href*="music.youtube.com"],ytd-watch-metadata ytd-horizontal-card-list-renderer,ytd-watch-metadata a[href*="music.youtube.com"]');
          if(g && g.toLowerCase()!=='music' && !hasMC && !/topic$|vevo$/i.test(a)) nm=true;
        }
      }
      if(!hm && host.indexOf('music.apple.com')!==-1 && window.MusicKit){
        try{
          var mk=window.MusicKit.getInstance();
          if(mk){
            p=Number(mk.currentPlaybackTime); d=Number(mk.currentPlaybackDuration);
            pa=!mk.isPlaying; hm=true; cs=(isFinite(d)&&d>0);
            var item=mk.nowPlayingItem;
            if(item&&item.attributes){
              t=item.attributes.name||t; a=item.attributes.artistName||a; al=item.attributes.albumName||al;
              if(item.attributes.artwork&&typeof item.attributes.artwork.url==='string'){
                art=item.attributes.artwork.url.split('{w}').join('600').split('{h}').join('600');
              }
            }
          }
        }catch(e){}
      }
      if(!hm && host.indexOf('open.spotify.com')!==-1){
        var pe=document.querySelector('[data-testid="playback-position"]');
        var de=document.querySelector('[data-testid="playback-duration"]');
        var pb=document.querySelector('[data-testid="control-button-playpause"]');
        p=parseClock(pe&&pe.textContent);
        var dRaw=String(de&&de.textContent||'').trim();
        var dParsed=parseClock(dRaw);
        d=(dRaw.indexOf('-')===0 && p>=0 && dParsed>=0)?(p+dParsed):dParsed;
        if(p>=0 && d>0){
          hm=true; cs=!!document.querySelector('[data-testid="progress-bar"]');
          var mState=navigator.mediaSession&&navigator.mediaSession.playbackState;
          if(mState==='playing'||mState==='paused'){
            pa=(mState!=='playing');
          } else {
            var lbl=(pb&&pb.getAttribute('aria-label')||'').toLowerCase();
            pa=(lbl.indexOf('play')!==-1 && lbl.indexOf('pause')===-1);
          }
        }
      }
      if(!hm && host.indexOf('soundcloud.com')!==-1){
        var sc=document.querySelector('.playbackTimeline__progressWrapper[role="progressbar"]');
        var scPlay=document.querySelector('.playControl');
        if(sc){
          p=Number(sc.getAttribute('aria-valuenow')||-1); d=Number(sc.getAttribute('aria-valuemax')||0);
          if(p>=0 && d>0){hm=true; cs=true; pa=!(scPlay&&scPlay.classList.contains('playing'));}
        }
      }
      if(!hm){
        var media=findMedia(document);
        var m=media.find(function(e){return !e.paused&&isFinite(e.duration)&&e.duration>0;})||media.find(function(e){return isFinite(e.duration)&&e.duration>0;})||media[0];
        if(m){
          p=isFinite(m.currentTime)?m.currentTime:-1;
          d=isFinite(m.duration)?m.duration:0;
          r=isFinite(m.playbackRate)&&m.playbackRate>0?m.playbackRate:1;
          pa=!!m.paused; mu=!!m.muted||m.volume===0; hm=true; cs=(isFinite(d)&&d>0);
        }
      }
      return JSON.stringify({t:t,a:a,al:al,art:art,p:p,d:d,r:r,pa:pa,mu:mu,ad:ad,lv:lv,tr:tr,hm:hm,cs:cs,nm:nm,cco:cco,hcc:hcc,ccu:ccu,ccl:ccl,cct:cct});
    }catch(e){return '';}})()
    """

    func pollBrowserLocked(
        descriptor: PlayerDescriptor,
        runningBundleID: String,
        isAudioActive: Bool,
        stickyTab: BrowserTabHandle?
    ) -> PlayerSnapshot? {
        let isSafari = (descriptor.driver == .safariBrowser)
        let isArc = (runningBundleID == "company.thebrowser.Browser")
        let listScript: String
        if isSafari {
            listScript = """
            if application id "\(runningBundleID)" is running then
                tell application id "\(runningBundleID)"
                    set outList to {}
                    repeat with w in windows
                        try
                            set wid to id of w
                            set curTab to current tab of w
                            set curURL to ""
                            try
                                set curURL to URL of curTab
                            end try
                            set tIdx to 0
                            repeat with t in tabs of w
                                set tIdx to tIdx + 1
                                try
                                    set u to URL of t
                                    set n to name of t
                                    if u is not missing value then
                                        set isAct to (u is curURL)
                                        set end of outList to {wid, tIdx, isAct, u, n}
                                    end if
                                end try
                            end repeat
                        end try
                    end repeat
                    return outList
                end tell
            end if
            """
        } else if isArc {
            listScript = """
            if application id "\(runningBundleID)" is running then
                tell application id "\(runningBundleID)"
                    set outList to {}
                    repeat with w in windows
                        try
                            set wid to id of w
                            set actID to ""
                            try
                                set actID to id of active tab of w
                            end try
                            set tIdx to 0
                            repeat with t in tabs of w
                                set tIdx to tIdx + 1
                                try
                                    set u to URL of t
                                    set n to title of t
                                    if u is not missing value then
                                        set isAct to ((id of t) is actID)
                                        set end of outList to {wid, tIdx, isAct, u, n}
                                    end if
                                end try
                            end repeat
                        end try
                    end repeat
                    return outList
                end tell
            end if
            """
        } else {
            listScript = """
            if application id "\(runningBundleID)" is running then
                tell application id "\(runningBundleID)"
                    set outList to {}
                    repeat with w in windows
                        try
                            set wid to id of w
                            set actIdx to active tab index of w
                            set tIdx to 0
                            repeat with t in tabs of w
                                set tIdx to tIdx + 1
                                try
                                    set u to URL of t
                                    set n to title of t
                                    if u is not missing value then
                                        set isAct to (tIdx is actIdx)
                                        set end of outList to {wid, tIdx, isAct, u, n}
                                    end if
                                end try
                            end repeat
                        end try
                    end repeat
                    return outList
                end tell
            end if
            """
        }

        guard let output = executeLocked(key: "tabs2_\(runningBundleID)", source: listScript, bundleID: runningBundleID),
              output.numberOfItems > 0 else {
            return nil
        }

        var musicTabs: [RawBrowserTab] = []
        for idx in 1...output.numberOfItems {
            guard let item = output.atIndex(idx), item.numberOfItems >= 5 else { continue }
            let wid = Int(item.atIndex(1)?.int32Value ?? 0)
            let tIdx = Int(item.atIndex(2)?.int32Value ?? 1)
            let isAct = item.atIndex(3)?.booleanValue ?? false
            let url = item.atIndex(4)?.stringValue ?? ""
            let title = item.atIndex(5)?.stringValue ?? ""
            guard let service = WebMusicDomainParser.serviceName(forURL: url) else { continue }
            let isDedicated = Self.isDedicatedMusicURL(url)
            let match = WebMusicDomainParser.parseTitle(title, urlString: url, appDisplayName: service)
            // Keep dedicated music domains even if tab title hasn't formatted yet (JS MediaSession/DOM provides exact track)
            if match == nil && !isDedicated { continue }
            musicTabs.append(RawBrowserTab(
                winID: wid,
                tabIndex: tIdx,
                url: url,
                title: title,
                service: service,
                match: match,
                isActiveTab: isAct,
                isDedicatedMusicDomain: isDedicated
            ))
        }
        guard !musicTabs.isEmpty else { return nil }

        // Probe JS across candidate tabs when JS isn't in 8s backoff
        var probed: [(tab: RawBrowserTab, js: BrowserJSState?)] = []
        let jsBlockedNow = isJSBlockedLocked(for: runningBundleID)
        var observedJSBlocked = jsBlockedNow
        var probedAny = false

        let ytCaptionsEnabled = (UserDefaults.standard.object(forKey: AppSettingKey.youtubeCaptionsEnabled) == nil)
            ? true
            : UserDefaults.standard.bool(forKey: AppSettingKey.youtubeCaptionsEnabled)

        let stickyMatchesThisBrowser = (stickyTab?.runningBundleID == runningBundleID)
        if !jsBlockedNow {
            // Prioritize sticky tab, dedicated music domains, then active tab (cap at 5 music tabs per poll)
            let ordered = musicTabs.sorted { a, b in
                let aSticky = stickyMatchesThisBrowser && (stickyTab?.windowID == a.winID && stickyTab?.tabIndex == a.tabIndex)
                let bSticky = stickyMatchesThisBrowser && (stickyTab?.windowID == b.winID && stickyTab?.tabIndex == b.tabIndex)
                if aSticky != bSticky { return aSticky }
                if a.isDedicatedMusicDomain != b.isDedicatedMusicDomain { return a.isDedicatedMusicDomain }
                if a.isActiveTab != b.isActiveTab { return a.isActiveTab }
                return false
            }.prefix(5)

            for tab in ordered {
                probedAny = true
                let (jsState, blocked) = queryTabJSLocked(
                    runningBundleID: runningBundleID,
                    isSafari: isSafari,
                    isArc: isArc,
                    windowID: tab.winID,
                    tabIndex: tab.tabIndex
                )
                if blocked {
                    observedJSBlocked = true
                    break
                }
                // Filter out non-music YouTube categories ONLY when YouTube Captions (CC) are disabled or video has no CC
                if jsState?.nonMusicCategory == true {
                    let allowForCC = ytCaptionsEnabled && (jsState?.ccActive == true || jsState?.hasCaptions == true)
                    if !allowForCC {
                        continue
                    }
                }
                // If tab has no title match and JS didn't produce a track title either, skip it
                if tab.match == nil && (jsState == nil || jsState!.title.isEmpty) {
                    continue
                }
                probed.append((tab, jsState))
                if let js = jsState, js.hasMediaElement && !js.paused && !js.muted && !js.isAd {
                    break
                }
            }
        }

        // Rank multi-tab candidates: Playing && !Ad && !Muted > Playing > Dedicated Music > Sticky > Active Tab
        let chosen: (tab: RawBrowserTab, js: BrowserJSState?)
        if !probed.isEmpty {
            chosen = probed.max { lhs, rhs in
                func score(_ item: (tab: RawBrowserTab, js: BrowserJSState?)) -> Int {
                    var s = 0
                    if let js = item.js, js.hasMediaElement {
                        if !js.paused && !js.muted && !js.isAd { s += 1000 }
                        else if !js.paused && !js.isAd { s += 500 }
                        else if js.isAd { s += 150 }
                    }
                    if item.tab.isDedicatedMusicDomain { s += 100 }
                    if stickyMatchesThisBrowser && stickyTab?.windowID == item.tab.winID && stickyTab?.tabIndex == item.tab.tabIndex { s += 80 }
                    if item.tab.isActiveTab { s += 40 }
                    return s
                }
                return score(lhs) < score(rhs)
            }!
        } else if probedAny && !observedJSBlocked {
            // Every probed tab was a non-music video or had no active track
            return nil
        } else {
            let parsedTabs = musicTabs.filter { $0.match != nil }
            guard let bestTab = parsedTabs.first(where: { $0.isDedicatedMusicDomain && $0.isActiveTab })
                ?? parsedTabs.first(where: { $0.isDedicatedMusicDomain })
                ?? parsedTabs.first(where: { $0.isActiveTab })
                ?? parsedTabs.first else {
                return nil
            }
            chosen = (bestTab, nil)
        }

        let tab = chosen.tab
        let js = chosen.js

        // If YouTube SPA is mid-transition between videos, skip 1 cycle rather than polluting the new song with old time
        if js?.isTransitioning == true {
            return nil
        }

        // If YouTube DOM reports a non-music video category (e.g. Tech/Reviews/Podcasts), allow when YouTube CC is enabled & available!
        let isNonMusicWithCC = (js?.nonMusicCategory == true) && ytCaptionsEnabled && (js?.ccActive == true || js?.hasCaptions == true)
        if js?.nonMusicCategory == true && !isNonMusicWithCC {
            return nil
        }

        var finalTrack = tab.match?.trackName ?? ""
        var finalArtist = tab.match?.artistName ?? ""
        var finalAlbum = tab.match?.albumName ?? ""
        var artworkURL: String?
        var duration: Double = 0
        var position: Double = 0
        var playbackRate: Double = 1.0
        var isPlaying = isAudioActive
        var clockMode: ClockMode = .approximate
        var caps: PlayerCapabilities = observedJSBlocked ? .approxBrowserNoJS : .approxWindowOnly

        let videoID = WebMusicDomainParser.extractYouTubeVideoID(from: tab.url)
        let isStandardYouTube = tab.url.lowercased().contains("youtube.com/")
            && !tab.url.lowercased().contains("music.youtube.com")
        // Guard against stale YouTube SPA mediaSession.artwork still pointing to the previous video's thumbnail
        var validJSArtwork = js?.artworkURL ?? ""
        if let vid = videoID, !validJSArtwork.isEmpty,
           validJSArtwork.contains("ytimg.com/vi/") && !validJSArtwork.contains("/vi/\(vid)/") {
            validJSArtwork = ""
        }
        let jsAlreadyComplete = (js.map { !$0.title.isEmpty && !$0.artist.isEmpty && !validJSArtwork.isEmpty } ?? false)
        if let videoID, !jsAlreadyComplete, let oembed = YouTubeOEmbedResolver.shared.resolveSync(videoID: videoID) {
            if isNonMusicWithCC || (isStandardYouTube && ytCaptionsEnabled && js == nil) {
                // Keep full video title & channel name for YouTube videos so "Title - Subtitle" isn't split into Artist/Track
                if !oembed.rawTitle.isEmpty { finalTrack = oembed.rawTitle }
                if !oembed.rawAuthor.isEmpty { finalArtist = oembed.rawAuthor }
            } else {
                if !oembed.title.isEmpty { finalTrack = oembed.title }
                if !oembed.artist.isEmpty { finalArtist = oembed.artist }
            }
            if let art = oembed.artworkURL { artworkURL = art }
        }
        if let videoID, artworkURL == nil && validJSArtwork.isEmpty {
            artworkURL = "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"
        }

        if let js {
            if !js.title.isEmpty {
                finalTrack = isNonMusicWithCC ? js.title.trimmingCharacters(in: .whitespacesAndNewlines) : WebMusicDomainParser.cleanTrackDecorators(js.title)
            }
            if !js.artist.isEmpty { finalArtist = WebMusicDomainParser.cleanArtistDecorators(js.artist) }
            if !js.album.isEmpty { finalAlbum = js.album }
            if !validJSArtwork.isEmpty { artworkURL = validJSArtwork }
            if js.duration > 0 { duration = js.duration }
            if js.playbackRate > 0 { playbackRate = js.playbackRate }
            if js.hasMediaElement && js.position >= 0 {
                position = js.position
                isPlaying = !js.paused
                clockMode = .exact
                caps = [.exactClock, .canControlPlayback, .hasPlaybackRate]
                if js.canSeek && !js.isAd && !js.isLive {
                    caps.insert(.canSeek)
                }
                if js.isAd {
                    caps.insert(.isAdPlaying)
                }
            }
        }

        guard !finalTrack.isEmpty else { return nil }

        let trackID: String
        if let videoID {
            trackID = "yt:\(videoID)"
        } else {
            trackID = "web:\(descriptor.id):\(finalTrack.lowercased())-\(finalArtist.lowercased())"
        }

        let track = TrackModel(
            id: trackID,
            name: finalTrack,
            artist: finalArtist,
            album: finalAlbum,
            artworkURL: artworkURL,
            duration: duration,
            sourceID: descriptor.id,
            sourceDisplayName: "\(tab.service) (\(descriptor.displayName))",
            audioBundleID: runningBundleID,
            capabilities: caps,
            clockMode: clockMode,
            playbackRate: playbackRate,
            isStrictMusicSource: !isStandardYouTube,
            youtubeVideoID: videoID,
            youtubeCaptionURL: (js?.captionURL.isEmpty == false) ? js?.captionURL : nil,
            youtubeCaptionLang: (js?.captionLang.isEmpty == false) ? js?.captionLang : nil,
            youtubeCaptionsActive: js?.ccActive ?? false,
            youtubeIsNonMusicVideo: isNonMusicWithCC,
            youtubeLiveCaptionText: (js?.liveCaptionText.isEmpty == false) ? js?.liveCaptionText : nil
        )
        let handle = BrowserTabHandle(
            canonicalBundleID: descriptor.id,
            runningBundleID: runningBundleID,
            windowID: tab.winID,
            tabIndex: tab.tabIndex,
            url: tab.url,
            isSafari: isSafari
        )
        return PlayerSnapshot(
            track: track,
            position: position,
            isPlaying: isPlaying,
            priority: descriptor.priority + (isPlaying ? 20 : 0),
            layerRank: (clockMode == .exact) ? 2 : 1,
            browserTab: handle
        )
    }

    private func isJSBlockedError(num: Int, message: String) -> Bool {
        if num == -1728 { return false } // errAENoSuchObject (tab/window closed)
        if num == 12 { return true }
        let msg = message.lowercased()
        if msg.contains("apple events") || msg.contains("develop") || msg.contains("turned off") {
            return true
        }
        return msg.contains("javascript") && (msg.contains("allow") || msg.contains("disabled") || msg.contains("enable"))
    }

    private func queryTabJSLocked(
        runningBundleID: String,
        isSafari: Bool,
        isArc: Bool,
        windowID: Int,
        tabIndex: Int
    ) -> (state: BrowserJSState?, jsBlocked: Bool) {
        let escapedJS = Self.universalProbeJS
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let scriptSrc: String
        if isSafari {
            scriptSrc = """
            tell application id "\(runningBundleID)"
                return do JavaScript "\(escapedJS)" in tab \(tabIndex) of window id \(windowID)
            end tell
            """
        } else if isArc {
            scriptSrc = """
            tell application id "\(runningBundleID)"
                tell tab \(tabIndex) of window id \(windowID)
                    return execute javascript "\(escapedJS)"
                end tell
            end tell
            """
        } else {
            scriptSrc = """
            tell application id "\(runningBundleID)"
                return execute tab \(tabIndex) of window id \(windowID) javascript "\(escapedJS)"
            end tell
            """
        }

        guard let script = NSAppleScript(source: scriptSrc) else { return (nil, false) }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? ""
            let num = (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            // Discriminate "Allow JavaScript from Apple Events" disabled vs transient tab-closed errors
            if isJSBlockedError(num: num, message: msg) {
                markJSBlockedLocked(for: runningBundleID)
                return (nil, true)
            }
            if num == -1743 {
                deniedUntil[runningBundleID] = Date().addingTimeInterval(12.0)
            }
            return (nil, false)
        }

        clearJSBlockedLocked(for: runningBundleID)
        guard let json = out.stringValue, !json.isEmpty,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false)
        }
        return (BrowserJSState(
            title: dict["t"] as? String ?? "",
            artist: dict["a"] as? String ?? "",
            album: dict["al"] as? String ?? "",
            artworkURL: dict["art"] as? String ?? "",
            position: (dict["p"] as? NSNumber)?.doubleValue ?? -1,
            duration: (dict["d"] as? NSNumber)?.doubleValue ?? 0,
            playbackRate: (dict["r"] as? NSNumber)?.doubleValue ?? 1.0,
            paused: (dict["pa"] as? Bool) ?? true,
            muted: (dict["mu"] as? Bool) ?? false,
            isAd: (dict["ad"] as? Bool) ?? false,
            isLive: (dict["lv"] as? Bool) ?? false,
            isTransitioning: (dict["tr"] as? Bool) ?? false,
            hasMediaElement: (dict["hm"] as? Bool) ?? false,
            canSeek: (dict["cs"] as? Bool) ?? false,
            nonMusicCategory: (dict["nm"] as? Bool) ?? false,
            ccActive: (dict["cco"] as? Bool) ?? false,
            hasCaptions: (dict["hcc"] as? Bool) ?? false,
            captionURL: dict["ccu"] as? String ?? "",
            captionLang: dict["ccl"] as? String ?? "",
            liveCaptionText: dict["cct"] as? String ?? ""
        ), false)
    }

    /// Executes a targeted control command (seek / playPause / next / previous) directly on the exact background browser tab.
    func executeBrowserControlLocked(tab: BrowserTabHandle, actionJS: String) -> Bool {
        let escapedJS = actionJS
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let isArc = (tab.runningBundleID == "company.thebrowser.Browser")
        let scriptSrc: String
        if tab.isSafari {
            scriptSrc = """
            tell application id "\(tab.runningBundleID)"
                return do JavaScript "\(escapedJS)" in tab \(tab.tabIndex) of window id \(tab.windowID)
            end tell
            """
        } else if isArc {
            scriptSrc = """
            tell application id "\(tab.runningBundleID)"
                tell tab \(tab.tabIndex) of window id \(tab.windowID)
                    return execute javascript "\(escapedJS)"
                end tell
            end tell
            """
        } else {
            scriptSrc = """
            tell application id "\(tab.runningBundleID)"
                return execute tab \(tab.tabIndex) of window id \(tab.windowID) javascript "\(escapedJS)"
            end tell
            """
        }
        guard let script = NSAppleScript(source: scriptSrc) else { return false }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? ""
            let num = (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            if isJSBlockedError(num: num, message: msg) {
                markJSBlockedLocked(for: tab.runningBundleID)
            }
            return false
        }
        clearJSBlockedLocked(for: tab.runningBundleID)
        return out.stringValue == "ok"
    }
}

// MARK: - Layer 1B: Official Local HTTP API Pollers (Pear/th-ch YTM, YTMDesktop, Cider)

private enum LocalHTTPPlayerClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.28
        cfg.timeoutIntervalForResource = 0.35
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    static func pollPearYTM(port: UInt16, descriptor: PlayerDescriptor, runningBundleID: String) async -> PlayerSnapshot? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/v1/song-info") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let title = (json["title"] as? String) ?? ""
        let artist = (json["artist"] as? String) ?? ""
        guard !title.isEmpty else { return nil }
        let album = (json["album"] as? String) ?? ""
        let isPaused = (json["isPaused"] as? Bool) ?? true
        let elapsed = (json["elapsedSeconds"] as? NSNumber)?.doubleValue ?? 0
        let duration = (json["songDuration"] as? NSNumber)?.doubleValue ?? 0
        let artURL = (json["imageSrc"] as? String)
        let videoId = (json["videoId"] as? String) ?? ""

        let track = TrackModel(
            id: videoId.isEmpty ? "ytm:\(title)-\(artist)" : "yt:\(videoId)",
            name: WebMusicDomainParser.cleanTrackDecorators(title),
            artist: WebMusicDomainParser.cleanArtistDecorators(artist),
            album: album,
            artworkURL: (artURL?.isEmpty == false) ? artURL : nil,
            duration: duration,
            sourceID: descriptor.id,
            sourceDisplayName: descriptor.displayName,
            audioBundleID: runningBundleID,
            capabilities: .fullNative,
            clockMode: .exact
        )
        return PlayerSnapshot(track: track, position: elapsed, isPlaying: !isPaused, priority: descriptor.priority, layerRank: 3, browserTab: nil)
    }

    static func pollYTMDesktop(port: UInt16, descriptor: PlayerDescriptor, runningBundleID: String) async -> PlayerSnapshot? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/v1/state") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let video = json["video"] as? [String: Any] else {
            return nil
        }
        let title = (video["title"] as? String) ?? ""
        let artist = (video["author"] as? String) ?? ""
        guard !title.isEmpty else { return nil }
        let album = (video["album"] as? String) ?? ""
        let duration = (video["durationSeconds"] as? NSNumber)?.doubleValue ?? 0
        let player = json["player"] as? [String: Any]
        let trackState = (player?["trackState"] as? NSNumber)?.intValue ?? 0
        let position = (player?["videoProgress"] as? NSNumber)?.doubleValue ?? 0
        let thumbs = video["thumbnails"] as? [[String: Any]]
        let artURL = thumbs?.last?["url"] as? String
        let vid = (video["id"] as? String) ?? ""

        let track = TrackModel(
            id: vid.isEmpty ? "ytmd:\(title)-\(artist)" : "yt:\(vid)",
            name: WebMusicDomainParser.cleanTrackDecorators(title),
            artist: WebMusicDomainParser.cleanArtistDecorators(artist),
            album: album,
            artworkURL: artURL,
            duration: duration,
            sourceID: descriptor.id,
            sourceDisplayName: descriptor.displayName,
            audioBundleID: runningBundleID,
            capabilities: .fullNative,
            clockMode: .exact
        )
        return PlayerSnapshot(track: track, position: position, isPlaying: trackState == 1, priority: descriptor.priority, layerRank: 3, browserTab: nil)
    }

    static func pollCider(port: UInt16, descriptor: PlayerDescriptor, runningBundleID: String) async -> PlayerSnapshot? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/v1/playback/now-playing") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = json["info"] as? [String: Any] else {
            return nil
        }
        let title = (info["name"] as? String) ?? ""
        let artist = (info["artistName"] as? String) ?? ""
        guard !title.isEmpty else { return nil }
        let album = (info["albumName"] as? String) ?? ""
        let durMs = (info["durationInMillis"] as? NSNumber)?.doubleValue ?? 0
        let pos = (info["currentPlaybackTime"] as? NSNumber)?.doubleValue ?? 0
        var isPlaying: Bool
        if let p = info["isPlaying"] as? Bool {
            isPlaying = p
        } else if let playingURL = URL(string: "http://127.0.0.1:\(port)/api/v1/playback/is-playing"),
                  let (pData, pResp) = try? await session.data(from: playingURL),
                  let pHttp = pResp as? HTTPURLResponse, pHttp.statusCode == 200,
                  let pJson = try? JSONSerialization.jsonObject(with: pData) as? [String: Any],
                  let pFlag = pJson["is_playing"] as? Bool {
            isPlaying = pFlag
        } else {
            isPlaying = false
        }
        var artURL: String?
        if let artDict = info["artwork"] as? [String: Any], var raw = artDict["url"] as? String {
            raw = raw.replacingOccurrences(of: "{w}", with: "600").replacingOccurrences(of: "{h}", with: "600")
            artURL = raw
        }

        let track = TrackModel(
            id: "cider:\(title)-\(artist)",
            name: title,
            artist: artist,
            album: album,
            artworkURL: artURL,
            duration: durMs / 1000.0,
            sourceID: descriptor.id,
            sourceDisplayName: descriptor.displayName,
            audioBundleID: runningBundleID,
            capabilities: .fullNative,
            clockMode: .exact
        )
        return PlayerSnapshot(track: track, position: pos, isPlaying: isPlaying, priority: descriptor.priority, layerRank: 3, browserTab: nil)
    }

    static func sendLocalControl(port: UInt16, path: String, body: [String: Any]? = nil) {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        if let body, let data = try? JSONSerialization.data(withJSONObject: body) {
            req.httpBody = data
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        session.dataTask(with: req).resume()
    }
}

// MARK: - Layer 2: Direct In-Process MediaRemote Adapter (Sanctioned macOS 13–15.3 Native Support)

private final class OnceGate: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    func tryFire() -> Bool {
        state.withLock { fired in
            if fired { return false }
            fired = true
            return true
        }
    }
}

private final class DirectMediaRemoteAdapter: @unchecked Sendable {
    static let shared = DirectMediaRemoteAdapter()

    private typealias GetInfoFn = @convention(c) (DispatchQueue, @escaping @convention(block) (CFDictionary?) -> Void) -> Void
    private typealias GetIsPlayingFn = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void
    private typealias GetClientFn = @convention(c) (DispatchQueue, @escaping @convention(block) (AnyObject?) -> Void) -> Void
    private typealias ClientBundleIDFn = @convention(c) (AnyObject) -> CFString?
    private typealias SendCommandFn = @convention(c) (UInt32, CFDictionary?) -> Bool

    private struct ProbeState {
        var consecutiveEmptyCount: Int = 0
        var lastProbeAttempt: Date = .distantPast
    }

    private let queue = DispatchQueue(label: "com.lyricsmenubar.ipc.mediaremote", qos: .utility)
    private let getInfoFn: GetInfoFn?
    private let getIsPlayingFn: GetIsPlayingFn?
    private let getClientFn: GetClientFn?
    private let clientBundleIDFn: ClientBundleIDFn?
    private let sendCommandFn: SendCommandFn?

    private let probeState = OSAllocatedUnfairLock(initialState: ProbeState())
    private var isAvailable: Bool { getInfoFn != nil }

    private struct MRInfoSnapshot: Sendable {
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let playbackRate: Double
        let elapsed: Double
        let artworkData: Data?
    }

    private init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY)
        if let handle {
            getInfoFn = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo").map { unsafeBitCast($0, to: GetInfoFn.self) }
            getIsPlayingFn = dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying").map { unsafeBitCast($0, to: GetIsPlayingFn.self) }
            getClientFn = dlsym(handle, "MRMediaRemoteGetNowPlayingClient").map { unsafeBitCast($0, to: GetClientFn.self) }
            let bidSym = dlsym(handle, "MRNowPlayingClientGetBundleIdentifier")
                ?? dlsym(handle, "MRNowPlayingClientGetParentAppBundleIdentifier")
                ?? dlsym(handle, "MRMediaRemoteClientGetBundleIdentifier")
            clientBundleIDFn = bidSym.map { unsafeBitCast($0, to: ClientBundleIDFn.self) }
            sendCommandFn = dlsym(handle, "MRMediaRemoteSendCommand").map { unsafeBitCast($0, to: SendCommandFn.self) }
        } else {
            getInfoFn = nil
            getIsPlayingFn = nil
            getClientFn = nil
            clientBundleIDFn = nil
            sendCommandFn = nil
        }
    }

    func queryNowPlaying() async -> PlayerSnapshot? {
        guard isAvailable, let getInfo = getInfoFn else { return nil }
        let shouldSkip = probeState.withLock { st -> Bool in
            if st.consecutiveEmptyCount >= 4 && Date().timeIntervalSince(st.lastProbeAttempt) < 60.0 {
                return true
            }
            st.lastProbeAttempt = Date()
            return false
        }
        if shouldSkip { return nil }

        let infoSnap: MRInfoSnapshot? = await withCheckedContinuation { continuation in
            let gate = OnceGate()
            getInfo(queue) { cfDict in
                guard gate.tryFire() else { return }
                guard let info = cfDict as? [String: Any],
                      let title = info["kMRMediaRemoteNowPlayingInfoTitle"] as? String,
                      !title.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let artist = (info["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
                let album = (info["kMRMediaRemoteNowPlayingInfoAlbum"] as? String) ?? ""
                let duration = (info["kMRMediaRemoteNowPlayingInfoDuration"] as? NSNumber)?.doubleValue ?? 0
                let playbackRate = (info["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber)?.doubleValue ?? 0
                var elapsed = (info["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? NSNumber)?.doubleValue ?? 0
                if playbackRate > 0, let ts = info["kMRMediaRemoteNowPlayingInfoTimestamp"] as? Date {
                    let delta = Date().timeIntervalSince(ts)
                    if delta > 0 && delta < 300 {
                        elapsed += delta * playbackRate
                    }
                }
                let artworkData = info["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data
                continuation.resume(returning: MRInfoSnapshot(
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration,
                    playbackRate: playbackRate,
                    elapsed: elapsed,
                    artworkData: artworkData
                ))
            }
            queue.asyncAfter(deadline: .now() + 0.35) {
                guard gate.tryFire() else { return }
                continuation.resume(returning: nil)
            }
        }

        guard let info = infoSnap else {
            probeState.withLock { $0.consecutiveEmptyCount = min(10, $0.consecutiveEmptyCount + 1) }
            return nil
        }
        probeState.withLock { $0.consecutiveEmptyCount = 0 }

        let isPlayingFlag: Bool
        if info.playbackRate > 0 {
            isPlayingFlag = true
        } else if let getIsPlaying = getIsPlayingFn {
            isPlayingFlag = await withCheckedContinuation { cont in
                let gate = OnceGate()
                getIsPlaying(queue) { playing in
                    guard gate.tryFire() else { return }
                    cont.resume(returning: playing)
                }
                queue.asyncAfter(deadline: .now() + 0.2) {
                    guard gate.tryFire() else { return }
                    cont.resume(returning: false)
                }
            }
        } else {
            isPlayingFlag = false
        }

        var clientBID = ""
        if let getClient = getClientFn, let getBID = clientBundleIDFn {
            clientBID = await withCheckedContinuation { cont in
                let gate = OnceGate()
                getClient(queue) { clientObj in
                    guard gate.tryFire() else { return }
                    if let obj = clientObj, let cfStr = getBID(obj) {
                        cont.resume(returning: cfStr as String)
                    } else {
                        cont.resume(returning: "")
                    }
                }
                queue.asyncAfter(deadline: .now() + 0.2) {
                    guard gate.tryFire() else { return }
                    cont.resume(returning: "")
                }
            }
        }

        let registry = MusicSourceRegistry.shared
        let canonical = registry.canonicalDescriptor(forBundleID: clientBID)
        let sourceID = canonical?.id ?? (clientBID.isEmpty ? "com.apple.mediaremote" : clientBID)
        let displayName = canonical?.displayName ?? registry.displayName(forBundleID: clientBID)
        let audioBID = clientBID.isEmpty ? sourceID : clientBID

        let track = TrackModel(
            id: "mr:\(sourceID):\(info.title.lowercased())-\(info.artist.lowercased())",
            name: WebMusicDomainParser.cleanTrackDecorators(info.title),
            artist: WebMusicDomainParser.cleanArtistDecorators(info.artist),
            album: info.album,
            artworkData: info.artworkData,
            duration: info.duration,
            sourceID: sourceID,
            sourceDisplayName: displayName,
            audioBundleID: audioBID,
            capabilities: [.exactClock, .canControlPlayback, .hasPlaybackRate],
            clockMode: .exact,
            playbackRate: info.playbackRate > 0 ? info.playbackRate : 1.0
        )
        return PlayerSnapshot(
            track: track,
            position: max(0, info.elapsed),
            isPlaying: isPlayingFlag,
            priority: canonical?.priority ?? 78,
            layerRank: 2,
            browserTab: nil
        )
    }

    @discardableResult
    func sendCommand(_ command: UInt32) -> Bool {
        let count = probeState.withLock { $0.consecutiveEmptyCount }
        guard let fn = sendCommandFn, count < 4 else { return false }
        return fn(command, nil)
    }
}

// MARK: - Layer 3B: Sanctioned Window-Title + CoreAudio Active-Output Inspector

private enum WindowTitlePlayerInspector {
    static func inspect(descriptor: PlayerDescriptor, app: NSRunningApplication, isAudioActive: Bool) -> PlayerSnapshot? {
        guard descriptor.supportsWindowTitleFallback else { return nil }
        let targetPID = app.processIdentifier
        let options: CGWindowListOption = [.excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for win in rawList {
            guard let ownerPID = win[kCGWindowOwnerPID as String] as? pid_t, ownerPID == targetPID else { continue }
            guard let title = win[kCGWindowName as String] as? String, !title.isEmpty else { continue }
            let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            if descriptor.category == .browser && !WebMusicDomainParser.hasKnownMusicServiceMarker(title) {
                continue
            }

            if let match = WebMusicDomainParser.parseTitle(title, appDisplayName: descriptor.displayName) {
                let track = TrackModel(
                    id: "win:\(descriptor.id):\(match.trackName.lowercased())-\(match.artistName.lowercased())",
                    name: match.trackName,
                    artist: match.artistName,
                    album: match.albumName,
                    duration: 0,
                    sourceID: descriptor.id,
                    sourceDisplayName: descriptor.displayName,
                    audioBundleID: app.bundleIdentifier ?? descriptor.id,
                    capabilities: .approxWindowOnly,
                    clockMode: .approximate
                )
                return PlayerSnapshot(
                    track: track,
                    position: 0,
                    isPlaying: isAudioActive,
                    priority: descriptor.priority + (isAudioActive ? 10 : 0),
                    layerRank: 1,
                    browserTab: nil
                )
            }
        }
        return nil
    }
}

// MARK: - Universal Multi-App Music IPC Bridge

@MainActor
public final class MusicIPCBridge: NSObject {
    public static let shared = MusicIPCBridge()

    private var timer: Timer?
    private var isPolling = false
    private var needsImmediateRepoll = false
    private var eventSequence: UInt64 = 0
    public private(set) var activeBrowserTab: BrowserTabHandle?

    public var sourceSelection: MusicSourceSelection {
        MusicSourceSelection(defaultsValue: UserDefaults.standard.string(forKey: AppSettingKey.musicSourceMode) ?? "Auto")
    }

    public var universalNowPlayingEnabled: Bool {
        if UserDefaults.standard.object(forKey: AppSettingKey.universalNowPlayingEnabled) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: AppSettingKey.universalNowPlayingEnabled)
    }

    private override init() {
        super.init()
        setupDistributedNotifications()
        setupWorkspaceNotifications()
        startPolling()
    }

    // MARK: - Notifications

    private func setupWorkspaceNotifications() {
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(self, selector: #selector(handleAppTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        wnc.addObserver(self, selector: #selector(handleAppLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        // Live recovery: when user switches back from Safari/Chrome after ticking "Allow JS from Apple Events", clear JS backoff & re-poll immediately!
        wnc.addObserver(self, selector: #selector(handleAppActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func handleAppActivated(_ notif: Notification) {
        if LyricsCoreEngine.shared.activeCapabilities.contains(.requiresBrowserJS) {
            OSAScriptExecutor.shared.clearAllJSBackoffs()
            pollActivePlayer()
        }
    }

    @objc private func handleAppTerminated(_ notif: Notification) {
        guard let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier else { return }
        let canonical = MusicSourceRegistry.shared.canonicalDescriptor(forBundleID: bid)?.id ?? bid
        let engine = LyricsCoreEngine.shared
        if activeBrowserTab?.canonicalBundleID == canonical || activeBrowserTab?.runningBundleID == bid {
            activeBrowserTab = nil
        }
        if engine.activeSourceID == canonical || engine.activeAudioBundleID == bid {
            eventSequence &+= 1
            engine.handleStopped(sourceID: canonical, threshold: 0, isNotRunning: true)
            pollActivePlayer()
        }
    }

    @objc private func handleAppLaunched(_ notif: Notification) {
        guard let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier,
              MusicSourceRegistry.shared.isKnownBundleID(bid) else { return }
        pollActivePlayer()
    }

    private func setupDistributedNotifications() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleSpotifyNotification(_:)), name: NSNotification.Name("com.spotify.client.PlaybackStateChanged"), object: nil)
        dnc.addObserver(self, selector: #selector(handleAppleMusicNotification(_:)), name: NSNotification.Name("com.apple.Music.playerInfo"), object: nil)
        dnc.addObserver(self, selector: #selector(handleSwinsianNotification(_:)), name: NSNotification.Name("com.swinsian.Swinsian-Track-Playing"), object: nil)
        dnc.addObserver(self, selector: #selector(handleSwinsianNotification(_:)), name: NSNotification.Name("com.swinsian.Swinsian-Track-Paused"), object: nil)
        dnc.addObserver(self, selector: #selector(handleSwinsianNotification(_:)), name: NSNotification.Name("com.swinsian.Swinsian-Track-Stopped"), object: nil)
        dnc.addObserver(self, selector: #selector(handleVOXNotification(_:)), name: NSNotification.Name("com.coppertino.Vox.trackChanged"), object: nil)
    }

    private func shouldAcceptNotification(fromSourceID sourceID: String, isPlaying: Bool) -> Bool {
        switch sourceSelection {
        case .specific(let bid):
            return bid == sourceID
        case .auto:
            let eng = LyricsCoreEngine.shared
            if !isPlaying && eng.isPlaying && eng.activeSourceID != sourceID {
                return false
            }
            return true
        }
    }

    @objc private func handleSpotifyNotification(_ notif: Notification) {
        guard let info = notif.userInfo else { return }
        let stateStr = (info["Player State"] as? String)?.lowercased() ?? ""
        let newIsPlaying = (stateStr == "playing")
        guard shouldAcceptNotification(fromSourceID: "com.spotify.client", isPlaying: newIsPlaying) else { return }

        let name = (info["Name"] as? String) ?? ""
        let artist = (info["Artist"] as? String) ?? ""
        let album = (info["Album"] as? String) ?? ""
        let trackId = (info["Track ID"] as? String) ?? ""

        var duration: Double = 0
        if let durNum = info["Duration"] as? NSNumber {
            duration = durNum.doubleValue / 1000.0
        } else if let durDouble = info["Duration"] as? Double {
            duration = durDouble / 1000.0
        }

        var position: Double = 0
        if let posNum = info["Playback Position"] as? NSNumber {
            position = posNum.doubleValue
        } else if let posDouble = info["Playback Position"] as? Double {
            position = posDouble
        }

        eventSequence &+= 1
        if stateStr == "stopped" {
            LyricsCoreEngine.shared.handleStopped(sourceID: "com.spotify.client", threshold: 1, isNotRunning: false)
            return
        }
        guard !name.isEmpty else { return }

        let engine = LyricsCoreEngine.shared
        let existingArtwork = (engine.currentTrack?.sourceID == "com.spotify.client"
            && engine.currentTrack?.name == name
            && engine.currentTrack?.artist == artist
            && engine.currentTrack?.album == album)
            ? engine.currentTrack?.artworkURL
            : nil
        let track = TrackModel(
            id: trackId.isEmpty ? "spotify:\(name)-\(artist)" : trackId,
            name: name,
            artist: artist,
            album: album,
            artworkURL: existingArtwork,
            duration: duration,
            sourceID: "com.spotify.client",
            sourceDisplayName: "Spotify",
            audioBundleID: "com.spotify.client",
            capabilities: duration > 0 ? .fullNative : [.exactClock, .canControlPlayback],
            clockMode: .exact
        )

        activeBrowserTab = nil
        engine.updatePlaybackState(track: track, position: position, isPlaying: newIsPlaying)
        ensurePollingInterval(isPlaying: newIsPlaying, isBrowserActive: false)

        if existingArtwork == nil {
            let expectedName = name
            let expectedArtist = artist
            Task {
                let script = """
                tell application id "com.spotify.client"
                    try
                        set t to current track
                        return {name of t, artist of t, artwork url of t}
                    on error
                        return {"", "", ""}
                    end try
                end tell
                """
                if let out = await OSAScriptExecutor.shared.executeAsync(key: "spotify_art_meta", source: script, bundleID: "com.spotify.client"),
                   out.numberOfItems >= 3 {
                    let curName = out.atIndex(1)?.stringValue ?? ""
                    let curArtist = out.atIndex(2)?.stringValue ?? ""
                    let urlStr = out.atIndex(3)?.stringValue ?? ""
                    if !urlStr.isEmpty && curName == expectedName && curArtist == expectedArtist {
                        LyricsCoreEngine.shared.setArtworkURLIfMissing(
                            urlStr,
                            expectedTrackName: expectedName,
                            expectedArtist: expectedArtist,
                            expectedSourceID: "com.spotify.client"
                        )
                    }
                }
            }
        }
    }

    @objc private func handleAppleMusicNotification(_ notif: Notification) {
        guard let info = notif.userInfo else { return }
        let stateStr = (info["Player State"] as? String)?.lowercased() ?? ""
        let newIsPlaying = (stateStr == "playing")
        guard shouldAcceptNotification(fromSourceID: "com.apple.Music", isPlaying: newIsPlaying) else { return }

        let name = (info["Name"] as? String) ?? ""
        let artist = (info["Artist"] as? String) ?? ""
        let album = (info["Album"] as? String) ?? ""

        var trackId = "apple:\(name)-\(artist)"
        if let pidNum = info["PersistentID"] as? NSNumber {
            trackId = String(format: "%016llX", pidNum.uint64Value)
        } else if let pidStr = info["PersistentID"] as? String, !pidStr.isEmpty {
            trackId = pidStr
        }

        var duration: Double = 0
        if let durNum = info["Total Time"] as? NSNumber {
            duration = durNum.doubleValue / 1000.0
        } else if let durDouble = info["Total Time"] as? Double {
            duration = durDouble / 1000.0
        }

        let engine = LyricsCoreEngine.shared
        let sameTrack = (engine.currentTrack?.sourceID == "com.apple.Music"
            && engine.currentTrack?.name == name
            && engine.currentTrack?.artist == artist)

        let position: Double
        if let posNum = info["Player Position"] as? NSNumber {
            position = posNum.doubleValue
        } else if let posDouble = info["Player Position"] as? Double {
            position = posDouble
        } else if sameTrack {
            position = engine.currentTime()
        } else {
            position = 0
        }

        eventSequence &+= 1
        if stateStr == "stopped" {
            engine.handleStopped(sourceID: "com.apple.Music", threshold: 1, isNotRunning: false)
            return
        }
        guard !name.isEmpty else {
            if stateStr.isEmpty {
                engine.handleStopped(sourceID: "com.apple.Music", threshold: 1, isNotRunning: false)
            }
            return
        }

        let track = TrackModel(
            id: trackId,
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            sourceID: "com.apple.Music",
            sourceDisplayName: "Apple Music",
            audioBundleID: "com.apple.Music",
            capabilities: duration > 0 ? .fullNative : [.exactClock, .canControlPlayback],
            clockMode: .exact
        )
        activeBrowserTab = nil
        engine.updatePlaybackState(track: track, position: position, isPlaying: newIsPlaying)
        ensurePollingInterval(isPlaying: newIsPlaying, isBrowserActive: false)
    }

    @objc private func handleSwinsianNotification(_ notif: Notification) {
        if notif.name.rawValue.hasSuffix("Stopped") {
            LyricsCoreEngine.shared.handleStopped(sourceID: "com.swinsian.Swinsian", threshold: 1, isNotRunning: false)
        } else {
            pollActivePlayer()
        }
    }

    @objc private func handleVOXNotification(_ notif: Notification) {
        pollActivePlayer()
    }

    // MARK: - Adaptive Polling Scheduler (2.0s browser active, 2.5s native active, 5.0s idle)

    private var currentPollInterval: TimeInterval = 2.5

    private func ensurePollingInterval(isPlaying: Bool, isBrowserActive: Bool) {
        let target: TimeInterval
        if isPlaying && isBrowserActive {
            target = 2.0
        } else if isPlaying {
            target = 2.5
        } else {
            target = 5.0
        }
        if timer == nil || abs(currentPollInterval - target) > 0.15 {
            scheduleTimer(interval: target)
        }
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        currentPollInterval = interval
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollActivePlayer()
            }
        }
        t.tolerance = interval * 0.2
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }

    public func startPolling() {
        scheduleTimer(interval: 2.0)
        pollActivePlayer()
    }

    public func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    public func cleanup() {
        stopPolling()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    public func clearAutomationDenialAndPoll(for bundleID: String) {
        OSAScriptExecutor.shared.clearDenial(for: bundleID)
        pollActivePlayer()
    }

    /// Explicitly retries Browser JS full-sync (called by Guided Setup Card's "Re-check" button) and reports whether Full Sync is now unlocked!
    public func retryBrowserSync(forBundleID bundleID: String) async -> Bool {
        OSAScriptExecutor.shared.clearDenial(for: bundleID)
        let registry = MusicSourceRegistry.shared
        guard let desc = registry.canonicalDescriptor(forBundleID: bundleID),
              let app = registry.runningApp(for: desc) else {
            return false
        }
        let runningBID = app.bundleIdentifier ?? desc.id
        if runningBID != bundleID {
            OSAScriptExecutor.shared.clearDenial(for: runningBID)
        }
        eventSequence &+= 1
        let activeAudioBundles = AudioTapBridge.activeOutputAudioBundleIDs()
        let isAudioActive = !AppCapabilities.supportsAudioTap
            || activeAudioBundles.contains(desc.id)
            || activeAudioBundles.contains(runningBID)
        let sticky = self.activeBrowserTab
        let snap = await OSAScriptExecutor.shared.runBlockAsync {
            OSAScriptExecutor.shared.pollBrowserLocked(
                descriptor: desc,
                runningBundleID: runningBID,
                isAudioActive: isAudioActive,
                stickyTab: sticky
            )
        }
        if let snap {
            self.activeBrowserTab = snap.browserTab
            LyricsCoreEngine.shared.updatePlaybackState(track: snap.track, position: snap.position, isPlaying: snap.isPlaying)
            ensurePollingInterval(isPlaying: snap.isPlaying, isBrowserActive: true)
            return !snap.track.capabilities.contains(.requiresBrowserJS)
        }
        return false
    }

    public func pollActivePlayer() {
        if isPolling {
            needsImmediateRepoll = true
            return
        }
        isPolling = true
        needsImmediateRepoll = false

        let seqAtStart = eventSequence
        let selection = self.sourceSelection
        let universalEnabled = self.universalNowPlayingEnabled
        let currentSourceID = LyricsCoreEngine.shared.activeSourceID
        let stickyTab = self.activeBrowserTab

        Task { [weak self] in
            let outcome = await Self.performUniversalPoll(
                selection: selection,
                universalEnabled: universalEnabled,
                stickySourceID: currentSourceID,
                stickyTab: stickyTab
            )
            self?.finishPoll(outcome: outcome, startedAtSeq: seqAtStart)
        }
    }

    private struct PollOutcome: Sendable {
        let winner: PlayerSnapshot?
        let stoppedSourceID: String
        let isNotRunning: Bool
    }

    private static func performUniversalPoll(
        selection: MusicSourceSelection,
        universalEnabled: Bool,
        stickySourceID: String,
        stickyTab: BrowserTabHandle?
    ) async -> PollOutcome {
        let registry = MusicSourceRegistry.shared
        let activeAudioBundles = AudioTapBridge.activeOutputAudioBundleIDs()

        if case .specific(let targetBID) = selection {
            guard let desc = registry.canonicalDescriptor(forBundleID: targetBID) else {
                if let mr = await DirectMediaRemoteAdapter.shared.queryNowPlaying(),
                   mr.track.sourceID == targetBID || mr.track.audioBundleID == targetBID {
                    return PollOutcome(winner: mr, stoppedSourceID: targetBID, isNotRunning: false)
                }
                return PollOutcome(winner: nil, stoppedSourceID: targetBID, isNotRunning: true)
            }
            guard let app = registry.runningApp(for: desc) else {
                return PollOutcome(winner: nil, stoppedSourceID: desc.id, isNotRunning: true)
            }
            let isAudioActive = activeAudioBundles.contains(desc.id)
                || (app.bundleIdentifier.map { activeAudioBundles.contains($0) } ?? false)
            if let snap = await pollSinglePlayer(desc: desc, app: app, isAudioActive: isAudioActive, stickyTab: stickyTab) {
                return PollOutcome(winner: snap, stoppedSourceID: desc.id, isNotRunning: false)
            }
            if let mr = await DirectMediaRemoteAdapter.shared.queryNowPlaying(), mr.track.sourceID == desc.id {
                return PollOutcome(winner: mr, stoppedSourceID: desc.id, isNotRunning: false)
            }
            return PollOutcome(winner: nil, stoppedSourceID: desc.id, isNotRunning: false)
        }

        // AUTO mode: Poll all running players cleanly
        let runningList = registry.runningPlayers()
        var candidates: [PlayerSnapshot] = []

        // Layer 1: Native & Local-API players
        for (desc, app) in runningList {
            if !universalEnabled && desc.id != "com.spotify.client" && desc.id != "com.apple.Music" {
                continue
            }
            let isAudioActive = activeAudioBundles.contains(desc.id)
                || (app.bundleIdentifier.map { activeAudioBundles.contains($0) } ?? false)
            switch desc.driver {
            case .spotify, .appleMusic, .swinsian, .vox, .vlc, .pearYTM, .ytmDesktop, .cider:
                if let snap = await pollSinglePlayer(desc: desc, app: app, isAudioActive: isAudioActive, stickyTab: stickyTab) {
                    candidates.append(snap)
                }
            default:
                break
            }
        }

        if let playingNative = candidates.filter({ $0.isPlaying && $0.layerRank == 3 }).max(by: { $0.priority < $1.priority }) {
            return PollOutcome(winner: playingNative, stoppedSourceID: playingNative.track.sourceID, isNotRunning: false)
        }

        // Layer 2: Direct In-Process MediaRemote (macOS 13–15.3)
        // Do NOT short-circuit when MediaRemote belongs to a browser or unknown client so Layer 3 Browser JS can unlock exact Seek + Ad detection!
        if universalEnabled, let mrSnap = await DirectMediaRemoteAdapter.shared.queryNowPlaying() {
            candidates.append(mrSnap)
            let mrDesc = registry.canonicalDescriptor(forBundleID: mrSnap.track.sourceID)
            let isBrowserOrUnknownMR = (mrDesc?.category == .browser) || (mrSnap.track.sourceID == "com.apple.mediaremote")
            if mrSnap.isPlaying && !isBrowserOrUnknownMR {
                return PollOutcome(winner: mrSnap, stoppedSourceID: mrSnap.track.sourceID, isNotRunning: false)
            }
        }

        // Layer 3: Sanctioned Desktop Window-Title + Multi-Tab Browser Probe
        if universalEnabled {
            let canDetectAudio = AppCapabilities.supportsAudioTap
            for (desc, app) in runningList {
                let isAudioActive = activeAudioBundles.contains(desc.id)
                    || (app.bundleIdentifier.map { activeAudioBundles.contains($0) } ?? false)

                switch desc.driver {
                case .windowAndAudio:
                    if let snap = WindowTitlePlayerInspector.inspect(descriptor: desc, app: app, isAudioActive: isAudioActive) {
                        candidates.append(snap)
                    }
                case .chromiumBrowser, .safariBrowser:
                    // Scan running browsers if outputting audio, sticky, frontmost, or on macOS 13 (no AudioTap process list)
                    let isFrontmost = app.isActive
                    if !canDetectAudio || isAudioActive || desc.id == stickySourceID || isFrontmost {
                        if let snap = await pollSinglePlayer(desc: desc, app: app, isAudioActive: isAudioActive, stickyTab: stickyTab) {
                            candidates.append(snap)
                        }
                    }
                case .pearYTM, .ytmDesktop, .cider:
                    if !candidates.contains(where: { $0.track.sourceID == desc.id }) {
                        if let snap = WindowTitlePlayerInspector.inspect(descriptor: desc, app: app, isAudioActive: isAudioActive) {
                            candidates.append(snap)
                        }
                    }
                default:
                    break
                }
            }
        }

        // Strict Arbiter: Playing > Sticky Paused > Highest Priority Paused
        // Prefer Browser JS (exact + canSeek) over MediaRemote when both are layerRank 2
        if let playingBest = candidates.filter({ $0.isPlaying }).max(by: { lhs, rhs in
            if lhs.layerRank != rhs.layerRank { return lhs.layerRank < rhs.layerRank }
            let lhsHasTab = lhs.browserTab != nil
            let rhsHasTab = rhs.browserTab != nil
            if lhsHasTab != rhsHasTab { return !lhsHasTab && rhsHasTab }
            return lhs.priority < rhs.priority
        }) {
            return PollOutcome(winner: playingBest, stoppedSourceID: playingBest.track.sourceID, isNotRunning: false)
        }

        if let stickyPaused = candidates.first(where: { $0.track.sourceID == stickySourceID }) {
            return PollOutcome(winner: stickyPaused, stoppedSourceID: stickyPaused.track.sourceID, isNotRunning: false)
        }

        if let pausedBest = candidates.max(by: { $0.priority < $1.priority }) {
            return PollOutcome(winner: pausedBest, stoppedSourceID: pausedBest.track.sourceID, isNotRunning: false)
        }

        return PollOutcome(winner: nil, stoppedSourceID: stickySourceID, isNotRunning: runningList.isEmpty)
    }

    private static func pollSinglePlayer(
        desc: PlayerDescriptor,
        app: NSRunningApplication,
        isAudioActive: Bool,
        stickyTab: BrowserTabHandle?
    ) async -> PlayerSnapshot? {
        let runningBID = app.bundleIdentifier ?? desc.id
        switch desc.driver {
        case .spotify:
            return await OSAScriptExecutor.shared.runBlockAsync { OSAScriptExecutor.shared.pollSpotifyLocked().snapshot }
        case .appleMusic:
            return await OSAScriptExecutor.shared.runBlockAsync { OSAScriptExecutor.shared.pollAppleMusicLocked().snapshot }
        case .swinsian:
            return await OSAScriptExecutor.shared.runBlockAsync { OSAScriptExecutor.shared.pollSwinsianLocked().snapshot }
        case .vox:
            return await OSAScriptExecutor.shared.runBlockAsync { OSAScriptExecutor.shared.pollVOXLocked().snapshot }
        case .vlc:
            return await OSAScriptExecutor.shared.runBlockAsync { OSAScriptExecutor.shared.pollVLCLocked().snapshot }
        case .pearYTM(let port):
            return await LocalHTTPPlayerClient.pollPearYTM(port: port, descriptor: desc, runningBundleID: runningBID)
        case .ytmDesktop(let port):
            return await LocalHTTPPlayerClient.pollYTMDesktop(port: port, descriptor: desc, runningBundleID: runningBID)
        case .cider(let port):
            return await LocalHTTPPlayerClient.pollCider(port: port, descriptor: desc, runningBundleID: runningBID)
        case .chromiumBrowser, .safariBrowser:
            return await OSAScriptExecutor.shared.runBlockAsync {
                OSAScriptExecutor.shared.pollBrowserLocked(
                    descriptor: desc,
                    runningBundleID: runningBID,
                    isAudioActive: isAudioActive,
                    stickyTab: stickyTab
                )
            }
        case .windowAndAudio:
            return WindowTitlePlayerInspector.inspect(descriptor: desc, app: app, isAudioActive: isAudioActive)
        }
    }

    private func finishPoll(outcome: PollOutcome, startedAtSeq: UInt64) {
        isPolling = false
        defer {
            if needsImmediateRepoll {
                needsImmediateRepoll = false
                pollActivePlayer()
            }
        }

        // Discard stale poll result if a fresher local control action or DNC arrived while polling
        guard eventSequence == startedAtSeq else { return }

        let engine = LyricsCoreEngine.shared
        guard let winner = outcome.winner else {
            activeBrowserTab = nil
            engine.handleStopped(sourceID: outcome.stoppedSourceID, threshold: 2, isNotRunning: outcome.isNotRunning)
            ensurePollingInterval(isPlaying: false, isBrowserActive: false)
            return
        }

        activeBrowserTab = winner.browserTab
        engine.updatePlaybackState(track: winner.track, position: winner.position, isPlaying: winner.isPlaying)
        ensurePollingInterval(isPlaying: winner.isPlaying, isBrowserActive: winner.browserTab != nil)
    }

    // MARK: - Apple Music Native Artwork (Runs on Serial OSA Executor!)

    /// Fetches Apple Music's embedded artwork along with whether it comes from a reliable local/downloaded track.
    /// IMPORTANT: On macOS Music.app, streaming catalog tracks (`class = URL track`, `downloaded = false`)
    /// notoriously return stale/mismatched `artwork 1` bytes via AppleScript while Music.app's UI shows the
    /// real catalog cover. Callers should prefer iTunes Search catalog artwork when `isReliableLocalArtwork == false`
    /// and only fall back to these bytes if offline / uncataloged.
    nonisolated public static func fetchAppleMusicArtworkData(
        expectedID: String,
        expectedName: String = ""
    ) -> (persistentID: String, data: Data?, isReliableLocalArtwork: Bool) {
        let escapedID = expectedID.hasPrefix("apple:") ? "" : expectedID.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedName = expectedName.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application id "com.apple.Music"
            if it is running then
                try
                    set aTrack to current track
                    set curId to persistent ID of aTrack
                    set curName to name of aTrack
                    set idOk to ("\(escapedID)" is "" or curId is equal to "\(escapedID)")
                    set nameOk to ("\(escapedName)" is "" or curName is equal to "\(escapedName)")
                    if idOk and nameOk then
                        set trackClass to ""
                        try
                            set trackClass to (class of aTrack as string)
                        end try
                        set isDownloaded to false
                        try
                            set isDownloaded to (downloaded of artwork 1 of aTrack)
                        end try
                        try
                            return {curId, trackClass, isDownloaded, raw data of artwork 1 of aTrack}
                        on error
                            return {curId, trackClass, isDownloaded, data of artwork 1 of aTrack}
                        end try
                    else
                        return {curId, "", false, ""}
                    end if
                on error
                    return {"", "", false, ""}
                end try
            else
                return {"", "", false, ""}
            end if
        end tell
        """
        guard let desc = OSAScriptExecutor.shared.executeSync(source: script, bundleID: "com.apple.Music") else {
            return ("", nil, false)
        }
        if desc.numberOfItems >= 4 {
            let curId = desc.atIndex(1)?.stringValue ?? ""
            let trackClass = (desc.atIndex(2)?.stringValue ?? "").lowercased()
            let isDownloaded = desc.atIndex(3)?.booleanValue ?? false
            // Trust AppleScript artwork directly ONLY for local file tracks or explicitly downloaded artwork
            let isReliableLocal = trackClass.contains("file track") || isDownloaded
            if let data = desc.atIndex(4)?.data, data.count > 64 {
                return (curId, data, isReliableLocal)
            }
            return (curId, nil, isReliableLocal)
        }
        return ("", nil, false)
    }

    // MARK: - Targeted Browser JS Actions

    private static func browserSeekJS(targetSeconds: Double) -> String {
        let t = String(format: "%.3f", max(0, targetSeconds))
        return """
        (function(){try{
          var target=\(t);
          var host=location.hostname.toLowerCase();
          if(host.indexOf('youtube.com')!==-1){
            var mp=document.getElementById('movie_player');
            if(mp && typeof mp.seekTo==='function'){ mp.seekTo(target, true); return 'ok'; }
          }
          if(host.indexOf('music.apple.com')!==-1 && window.MusicKit){
            var mk=window.MusicKit.getInstance();
            if(mk && typeof mk.seekToTime==='function'){ mk.seekToTime(target); return 'ok'; }
          }
          function findMedia(root){
            var list=[]; if(!root) return list;
            var els=root.querySelectorAll('video,audio'); for(var i=0;i<els.length;i++) list.push(els[i]);
            var all=root.querySelectorAll('*'); for(var j=0;j<all.length;j++){if(all[j].shadowRoot) list=list.concat(findMedia(all[j].shadowRoot));}
            return list;
          }
          var media=findMedia(document);
          var m=media.find(function(e){return !e.paused&&isFinite(e.duration)&&e.duration>0;})||media.find(function(e){return isFinite(e.duration)&&e.duration>0;});
          if(m){ m.currentTime=Math.min(m.duration, Math.max(0, target)); return 'ok'; }
          var bar=document.querySelector('[data-testid="progress-bar"],.playbackTimeline__progressWrapper,[data-test="progress-bar"],[data-testid="track_slider"]');
          var durEl=document.querySelector('[data-testid="playback-duration"]');
          var maxDur=0;
          if(bar && bar.getAttribute('aria-valuemax')) maxDur=Number(bar.getAttribute('aria-valuemax'));
          if(!maxDur && durEl){
            var p=durEl.textContent.trim().split(':').map(Number);
            if(p.length===2) maxDur=p[0]*60+p[1]; else if(p.length===3) maxDur=p[0]*3600+p[1]*60+p[2];
          }
          if(bar && maxDur>0){
            var rect=bar.getBoundingClientRect();
            var x=rect.left+rect.width*Math.min(1,Math.max(0,target/maxDur));
            var y=rect.top+rect.height/2;
            ['pointerdown','mousedown','mouseup','click'].forEach(function(ev){
              bar.dispatchEvent(new MouseEvent(ev,{bubbles:true,cancelable:true,clientX:x,clientY:y}));
            });
            return 'ok';
          }
          return 'no';
        }catch(e){return 'err';}})()
        """
    }

    private static let browserPlayPauseJS: String = """
    (function(){try{
      var host=location.hostname.toLowerCase();
      if(host.indexOf('music.youtube.com')!==-1){
        var b=document.querySelector('#play-pause-button'); if(b){b.click(); return 'ok';}
      }
      if(host.indexOf('youtube.com')!==-1){
        var mp=document.getElementById('movie_player');
        if(mp && typeof mp.getPlayerState==='function'){
          if(mp.getPlayerState()===1){mp.pauseVideo();} else {mp.playVideo();}
          return 'ok';
        }
      }
      if(host.indexOf('open.spotify.com')!==-1){
        var sb=document.querySelector('[data-testid="control-button-playpause"]'); if(sb){sb.click(); return 'ok';}
      }
      if(host.indexOf('music.apple.com')!==-1 && window.MusicKit){
        var mk=window.MusicKit.getInstance(); if(mk){ mk.isPlaying ? mk.pause() : mk.play(); return 'ok'; }
      }
      if(host.indexOf('soundcloud.com')!==-1){
        var sc=document.querySelector('.playControl'); if(sc){sc.click(); return 'ok';}
      }
      var m=document.querySelector('video,audio');
      if(m){ if(m.paused) m.play(); else m.pause(); return 'ok'; }
      return 'no';
    }catch(e){return 'err';}})()
    """

    private static let browserNextJS: String = """
    (function(){try{
      var host=location.hostname.toLowerCase();
      if(host.indexOf('music.youtube.com')!==-1){var b=document.querySelector('.next-button'); if(b){b.click(); return 'ok';}}
      if(host.indexOf('youtube.com')!==-1){var b=document.querySelector('.ytp-next-button'); if(b){b.click(); return 'ok';}}
      if(host.indexOf('open.spotify.com')!==-1){var b=document.querySelector('[data-testid="control-button-skip-forward"]'); if(b){b.click(); return 'ok';}}
      if(host.indexOf('music.apple.com')!==-1 && window.MusicKit){var mk=window.MusicKit.getInstance(); if(mk){mk.skipToNextItem(); return 'ok';}}
      if(host.indexOf('soundcloud.com')!==-1){var b=document.querySelector('.skipControl__next'); if(b){b.click(); return 'ok';}}
      var g=document.querySelector('[data-test="next"],[data-testid="next_track_button"]'); if(g){g.click(); return 'ok';}
      return 'no';
    }catch(e){return 'err';}})()
    """

    private static let browserPrevJS: String = """
    (function(){try{
      var host=location.hostname.toLowerCase();
      if(host.indexOf('music.youtube.com')!==-1){var b=document.querySelector('.previous-button'); if(b){b.click(); return 'ok';}}
      if(host.indexOf('youtube.com')!==-1){var b=document.querySelector('.ytp-prev-button'); if(b){b.click(); return 'ok';}}
      if(host.indexOf('open.spotify.com')!==-1){var b=document.querySelector('[data-testid="control-button-skip-back"]'); if(b){b.click(); return 'ok';}}
      if(host.indexOf('music.apple.com')!==-1 && window.MusicKit){var mk=window.MusicKit.getInstance(); if(mk){mk.skipToPreviousItem(); return 'ok';}}
      if(host.indexOf('soundcloud.com')!==-1){var b=document.querySelector('.skipControl__previous'); if(b){b.click(); return 'ok';}}
      var g=document.querySelector('[data-test="previous"],[data-testid="previous_track_button"]'); if(g){g.click(); return 'ok';}
      return 'no';
    }catch(e){return 'err';}})()
    """

    // MARK: - Unified Playback Controls (All Apps & Browsers + Anti-Hijack Guard)

    private func isAnyNativeMusicAppRunning() -> Bool {
        let nativeIDs = ["com.spotify.client", "com.apple.Music", "com.swinsian.Swinsian", "com.coppertino.Vox", "org.videolan.vlc"]
        return nativeIDs.contains { bid in
            NSRunningApplication.runningApplications(withBundleIdentifier: bid).contains { !$0.isTerminated }
        }
    }

    public func playPause() {
        let engine = LyricsCoreEngine.shared
        guard engine.currentTrack != nil else { return }
        eventSequence &+= 1
        let srcID = engine.activeSourceID
        let desc = MusicSourceRegistry.shared.canonicalDescriptor(forBundleID: srcID)

        switch desc?.driver {
        case .spotify:
            runOSACommand("playpause", bundleID: "com.spotify.client")
            engine.togglePlayStateLocal()
        case .appleMusic:
            runOSACommand("playpause", bundleID: "com.apple.Music")
            engine.togglePlayStateLocal()
        case .swinsian:
            runOSACommand("playpause", bundleID: "com.swinsian.Swinsian")
            engine.togglePlayStateLocal()
        case .vox:
            runOSACommand("playpause", bundleID: "com.coppertino.Vox")
            engine.togglePlayStateLocal()
        case .vlc:
            runOSACommand("play", bundleID: "org.videolan.vlc")
            engine.togglePlayStateLocal()
        case .pearYTM(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/toggle-play")
            engine.togglePlayStateLocal()
        case .ytmDesktop(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/command", body: ["command": "playPause"])
            engine.togglePlayStateLocal()
        case .cider(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/playback/playpause")
            engine.togglePlayStateLocal()
        case .safariBrowser, .chromiumBrowser:
            if let tab = activeBrowserTab, !engine.activeCapabilities.contains(.requiresBrowserJS) {
                engine.togglePlayStateLocal()
                let js = Self.browserPlayPauseJS
                Task {
                    _ = await OSAScriptExecutor.shared.runBlockAsync {
                        OSAScriptExecutor.shared.executeBrowserControlLocked(tab: tab, actionJS: js)
                    }
                }
            } else if !isAnyNativeMusicAppRunning() {
                if DirectMediaRemoteAdapter.shared.sendCommand(2) {
                    engine.togglePlayStateLocal()
                } else {
                    postSystemMediaKey(16)
                    engine.togglePlayStateLocal()
                }
            }
        default:
            if !isAnyNativeMusicAppRunning() {
                if DirectMediaRemoteAdapter.shared.sendCommand(2) {
                    engine.togglePlayStateLocal()
                } else {
                    postSystemMediaKey(16)
                    engine.togglePlayStateLocal()
                }
            }
        }
    }

    public func nextTrack() {
        let engine = LyricsCoreEngine.shared
        guard engine.currentTrack != nil else { return }
        eventSequence &+= 1
        let srcID = engine.activeSourceID
        let desc = MusicSourceRegistry.shared.canonicalDescriptor(forBundleID: srcID)

        switch desc?.driver {
        case .spotify:
            runOSACommand("next track", bundleID: "com.spotify.client")
        case .appleMusic:
            runOSACommand("next track", bundleID: "com.apple.Music")
        case .swinsian:
            runOSACommand("next track", bundleID: "com.swinsian.Swinsian")
        case .vox:
            runOSACommand("next", bundleID: "com.coppertino.Vox")
        case .vlc:
            runOSACommand("next", bundleID: "org.videolan.vlc")
        case .pearYTM(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/next")
        case .ytmDesktop(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/command", body: ["command": "next"])
        case .cider(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/playback/next")
        case .safariBrowser, .chromiumBrowser:
            if let tab = activeBrowserTab, !engine.activeCapabilities.contains(.requiresBrowserJS) {
                let js = Self.browserNextJS
                Task {
                    _ = await OSAScriptExecutor.shared.runBlockAsync {
                        OSAScriptExecutor.shared.executeBrowserControlLocked(tab: tab, actionJS: js)
                    }
                }
            } else if !isAnyNativeMusicAppRunning() {
                if !DirectMediaRemoteAdapter.shared.sendCommand(4) {
                    postSystemMediaKey(17)
                }
            }
        default:
            if !isAnyNativeMusicAppRunning() && !DirectMediaRemoteAdapter.shared.sendCommand(4) {
                postSystemMediaKey(17)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.pollActivePlayer()
        }
    }

    public func previousTrack() {
        let engine = LyricsCoreEngine.shared
        guard engine.currentTrack != nil else { return }
        let curTime = engine.currentTime()

        if engine.activeCapabilities.contains(.canSeek) && curTime > 3.0 && seek(to: 0) {
            return
        }

        eventSequence &+= 1
        let srcID = engine.activeSourceID
        let desc = MusicSourceRegistry.shared.canonicalDescriptor(forBundleID: srcID)

        switch desc?.driver {
        case .spotify:
            runOSACommand("previous track", bundleID: "com.spotify.client")
        case .appleMusic:
            runOSACommand("previous track", bundleID: "com.apple.Music")
        case .swinsian:
            runOSACommand("previous track", bundleID: "com.swinsian.Swinsian")
        case .vox:
            runOSACommand("previous", bundleID: "com.coppertino.Vox")
        case .vlc:
            runOSACommand("previous", bundleID: "org.videolan.vlc")
        case .pearYTM(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/previous")
        case .ytmDesktop(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/command", body: ["command": "previous"])
        case .cider(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/playback/previous")
        case .safariBrowser, .chromiumBrowser:
            if let tab = activeBrowserTab, !engine.activeCapabilities.contains(.requiresBrowserJS) {
                let js = Self.browserPrevJS
                Task {
                    _ = await OSAScriptExecutor.shared.runBlockAsync {
                        OSAScriptExecutor.shared.executeBrowserControlLocked(tab: tab, actionJS: js)
                    }
                }
            } else if !isAnyNativeMusicAppRunning() {
                if !DirectMediaRemoteAdapter.shared.sendCommand(5) {
                    postSystemMediaKey(18)
                }
            }
        default:
            if !isAnyNativeMusicAppRunning() && !DirectMediaRemoteAdapter.shared.sendCommand(5) {
                postSystemMediaKey(18)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.pollActivePlayer()
        }
    }

    @discardableResult
    public func seek(to time: Double) -> Bool {
        guard time.isFinite else { return false }
        let engine = LyricsCoreEngine.shared
        guard engine.activeCapabilities.contains(.canSeek) else { return false }

        let srcID = engine.activeSourceID
        let desc = MusicSourceRegistry.shared.canonicalDescriptor(forBundleID: srcID)
        guard let driver = desc?.driver else { return false }

        switch driver {
        case .safariBrowser, .chromiumBrowser:
            guard activeBrowserTab != nil else { return false }
        case .windowAndAudio:
            return false
        default:
            break
        }

        let maxDur = engine.effectiveDuration()
        let target = maxDur > 0 ? min(maxDur, max(0, time)) : max(0, time)
        let formatted = String(format: "%.3f", target)
        eventSequence &+= 1
        engine.seekLocal(to: target)

        switch driver {
        case .spotify:
            runOSACommand("set player position to \(formatted)", bundleID: "com.spotify.client")
        case .appleMusic:
            runOSACommand("set player position to \(formatted)", bundleID: "com.apple.Music")
        case .swinsian:
            runOSACommand("set player position to \(formatted)", bundleID: "com.swinsian.Swinsian")
        case .vox:
            runOSACommand("set current time to \(formatted)", bundleID: "com.coppertino.Vox")
        case .vlc:
            runOSACommand("set current time to \(Int(target))", bundleID: "org.videolan.vlc")
        case .pearYTM(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/seek-to", body: ["seconds": target])
        case .ytmDesktop(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/command", body: ["command": "seekTo", "data": Int(target)])
        case .cider(let port):
            LocalHTTPPlayerClient.sendLocalControl(port: port, path: "/api/v1/playback/seek", body: ["position": target])
        case .safariBrowser, .chromiumBrowser:
            guard let tab = activeBrowserTab else { return false }
            let js = Self.browserSeekJS(targetSeconds: target)
            Task {
                _ = await OSAScriptExecutor.shared.runBlockAsync {
                    OSAScriptExecutor.shared.executeBrowserControlLocked(tab: tab, actionJS: js)
                }
            }
        default:
            return false
        }
        return true
    }

    public func seekBy(delta: Double) -> Bool {
        let engine = LyricsCoreEngine.shared
        guard engine.activeCapabilities.contains(.canSeek) else { return false }
        return seek(to: engine.currentTime() + delta)
    }

    public func activateMusicApp() {
        let engine = LyricsCoreEngine.shared
        let bundleId = engine.activeAudioBundleID.isEmpty ? engine.activeSourceID : engine.activeAudioBundleID
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first(where: { !$0.isTerminated }) {
            running.activate(options: [])
            return
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func runOSACommand(_ command: String, bundleID: String) {
        let script = "tell application id \"\(bundleID)\" to \(command)"
        Task {
            _ = await OSAScriptExecutor.shared.executeAsync(source: script, bundleID: bundleID)
        }
    }

    private func postSystemMediaKey(_ keyCode: Int) {
        func send(keyDown: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: keyDown ? 0xA00 : 0xB00)
            let data1 = (keyCode << 16) | ((keyDown ? 0xA : 0xB) << 8)
            if let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )?.cgEvent {
                ev.post(tap: .cghidEventTap)
            }
        }
        send(keyDown: true)
        send(keyDown: false)
    }
}
