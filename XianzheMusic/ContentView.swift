import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers
import Network

// MARK: - 模型
struct Song: Codable, Identifiable, Equatable {
    var id: String          // 文件名
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var favorite: Bool = false
    var lastPlayed: Date? = nil
}

struct LyricLine: Identifiable { let id = UUID(); let time: Double; let text: String }

enum PlayMode: String, CaseIterable { case order = "顺序", shuffle = "随机", repeatOne = "单曲循环", repeatAll = "列表循环" }

// MARK: - 曲库
@MainActor
final class Library: ObservableObject {
    @Published var songs: [Song] = []
    @Published var covers: [String: UIImage] = [:]
    let dir: URL
    init() {
        dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Music")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        load()
    }
    var indexURL: URL { dir.appendingPathComponent("library.json") }
    func url(for song: Song) -> URL { dir.appendingPathComponent(song.id) }
    func load() {
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([Song].self, from: data) { songs = list }
        // 扫描沙盒里未入库的音频（Wi-Fi 上传/分享导入落盘后靠这个补齐）
        let exts = ["mp3","m4a","flac","wav","aac","ogg"]
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for f in files where exts.contains((f as NSString).pathExtension.lowercased()) && !songs.contains(where: { $0.id == f }) {
            Task { await self.addFile(at: dir.appendingPathComponent(f), copy: false) }
        }
        for s in songs { Task { await self.loadCover(s) } }
    }
    func save() {
        if let data = try? JSONEncoder().encode(songs) { try? data.write(to: indexURL) }
    }
    func importURLs(_ urls: [URL]) {
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            Task { await self.addFile(at: u, copy: true); if scoped { u.stopAccessingSecurityScopedResource() } }
        }
    }
    func addFile(at src: URL, copy: Bool) async {
        let ext = src.pathExtension.lowercased()
        if ext == "lrc" {
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            if copy { try? FileManager.default.removeItem(at: dest); try? FileManager.default.copyItem(at: src, to: dest) }
            return
        }
        var name = src.lastPathComponent
        var dest = dir.appendingPathComponent(name)
        if copy {
            var i = 1
            while FileManager.default.fileExists(atPath: dest.path) {
                name = src.deletingPathExtension().lastPathComponent + "-\(i)." + ext
                dest = dir.appendingPathComponent(name); i += 1
            }
            do { try FileManager.default.copyItem(at: src, to: dest) } catch { return }
        }
        if songs.contains(where: { $0.id == name }) { return }
        let asset = AVURLAsset(url: dest)
        var title = src.deletingPathExtension().lastPathComponent
        var artist = "未知歌手", album = "未知专辑", dur = 0.0
        if let d = try? await asset.load(.duration) { dur = CMTimeGetSeconds(d) }
        if let meta = try? await asset.load(.commonMetadata) {
            for item in meta {
                guard let key = item.commonKey else { continue }
                if key == .commonKeyTitle, let v = try? await item.load(.stringValue) { title = v }
                if key == .commonKeyArtist, let v = try? await item.load(.stringValue) { artist = v }
                if key == .commonKeyAlbumName, let v = try? await item.load(.stringValue) { album = v }
            }
        }
        let song = Song(id: name, title: title, artist: artist, album: album, duration: dur.isFinite ? dur : 0)
        songs.append(song); save()
        await loadCover(song)
    }
    func loadCover(_ song: Song) async {
        if covers[song.id] != nil { return }
        let asset = AVURLAsset(url: url(for: song))
        if let meta = try? await asset.load(.commonMetadata) {
            for item in meta where item.commonKey == .commonKeyArtwork {
                if let data = try? await item.load(.dataValue), let img = UIImage(data: data) {
                    covers[song.id] = img
                }
            }
        }
    }
    func lyrics(for song: Song) -> [LyricLine] {
        let lrc = dir.appendingPathComponent((song.id as NSString).deletingPathExtension + ".lrc")
        guard let text = try? String(contentsOf: lrc, encoding: .utf8) else { return [] }
        var out: [LyricLine] = []
        for line in text.components(separatedBy: .newlines) {
            // [mm:ss.xx]歌词
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = line[line.index(after: line.startIndex)..<close]
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { continue }
            let txt = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if !txt.isEmpty { out.append(LyricLine(time: m * 60 + s, text: txt)) }
        }
        return out.sorted { $0.time < $1.time }
    }
    func toggleFavorite(_ song: Song) {
        if let i = songs.firstIndex(where: { $0.id == song.id }) { songs[i].favorite.toggle(); save() }
    }
    func markPlayed(_ song: Song) {
        if let i = songs.firstIndex(where: { $0.id == song.id }) { songs[i].lastPlayed = Date(); save() }
    }
    func delete(_ song: Song) {
        songs.removeAll { $0.id == song.id }
        try? FileManager.default.removeItem(at: url(for: song))
        save()
    }
}

// MARK: - 播放器
@MainActor
final class Player: ObservableObject {
    @Published var current: Song? = nil
    @Published var isPlaying = false
    @Published var time: Double = 0
    @Published var mode: PlayMode = .order
    @Published var rate: Float = 1.0
    @Published var volume: Float = 1.0
    @Published var queue: [Song] = []
    @Published var sleepMinutes: Int = 0
    private var player: AVPlayer? = nil
    private var observer: Any? = nil
    private var sleepTask: Task<Void, Never>? = nil
    var library: Library? = nil

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        setupRemote()
    }
    func play(song: Song, in list: [Song]) {
        queue = list
        start(song)
    }
    private func start(_ song: Song) {
        guard let lib = library else { return }
        current = song; time = 0
        let item = AVPlayerItem(url: lib.url(for: song))
        if player == nil { player = AVPlayer(playerItem: item) } else { player?.replaceCurrentItem(with: item) }
        player?.volume = volume
        player?.play(); player?.rate = rate
        isPlaying = true
        lib.markPlayed(song)
        NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.ended() }
        }
        if let o = observer { player?.removeTimeObserver(o) }
        observer = player?.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            Task { @MainActor in
                guard let self else { return }
                self.time = CMTimeGetSeconds(t)
                self.updateNowPlaying()
            }
        }
        updateNowPlaying()
    }
    func toggle() {
        guard player != nil else { return }
        if isPlaying { player?.pause() } else { player?.play(); player?.rate = rate }
        isPlaying.toggle(); updateNowPlaying()
    }
    func seek(_ t: Double) {
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600))
        time = t
    }
    func setRate(_ r: Float) { rate = r; if isPlaying { player?.rate = r } }
    func setVolume(_ v: Float) { volume = v; player?.volume = v }
    func next(manual: Bool = true) {
        guard let cur = current, !queue.isEmpty else { return }
        if mode == .repeatOne && !manual { start(cur); return }
        if mode == .shuffle { start(queue.randomElement() ?? cur); return }
        let i = queue.firstIndex(where: { $0.id == cur.id }) ?? 0
        if i + 1 < queue.count { start(queue[i + 1]) }
        else if mode == .repeatAll || manual { start(queue[0]) }
        else { isPlaying = false }
    }
    func prev() {
        guard let cur = current, !queue.isEmpty else { return }
        if time > 3 { seek(0); return }
        let i = queue.firstIndex(where: { $0.id == cur.id }) ?? 0
        start(queue[(i - 1 + queue.count) % queue.count])
    }
    private func ended() { next(manual: false) }
    func setSleep(minutes: Int) {
        sleepMinutes = minutes
        sleepTask?.cancel()
        guard minutes > 0 else { return }
        sleepTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000)
            if Task.isCancelled { return }
            await MainActor.run { self?.player?.pause(); self?.isPlaying = false; self?.sleepMinutes = 0 }
        }
    }
    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in Task { @MainActor in if self?.isPlaying == false { self?.toggle() } }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in if self?.isPlaying == true { self?.toggle() } }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.prev() }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent {
                Task { @MainActor in self?.seek(e.positionTime) }
            }
            return .success
        }
    }
    private func updateNowPlaying() {
        guard let cur = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: cur.title,
            MPMediaItemPropertyArtist: cur.artist,
            MPMediaItemPropertyAlbumTitle: cur.album,
            MPMediaItemPropertyPlaybackDuration: cur.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0
        ]
        if let img = library?.covers[cur.id] {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

// MARK: - Wi-Fi 传歌（本地 HTTP 上传页）
@MainActor
final class WifiServer: ObservableObject {
    @Published var running = false
    @Published var address = ""
    @Published var received = 0
    private var listener: NWListener? = nil
    var library: Library? = nil

    func toggle() { running ? stop() : start() }
    func start() {
        guard let lib = library else { return }
        do {
            listener = try NWListener(using: .tcp, on: 8080)
        } catch { return }
        listener?.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.handle(conn, lib: lib) }
        }
        listener?.start(queue: .main)
        running = true
        address = "http://\(Self.localIP()):8080"
    }
    func stop() { listener?.cancel(); listener = nil; running = false }
    static func localIP() -> String {
        var addr = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        if getifaddrs(&ifaddr) == 0 {
            var p = ifaddr
            while let cur = p {
                let name = String(cString: cur.pointee.ifa_name)
                if name == "en0", cur.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(cur.pointee.ifa_addr, socklen_t(cur.pointee.ifa_addr.pointee.sa_len),
                                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    addr = String(cString: host)
                }
                p = cur.pointee.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        return addr
    }
    private func handle(_ conn: NWConnection, lib: Library) {
        conn.start(queue: .main)
        var buffer = Data()
        func recv() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, _ in
                Task { @MainActor in
                    guard let self else { return }
                    if let data { buffer.append(data) }
                    if let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                        let head = String(data: buffer[..<headEnd.lowerBound], encoding: .utf8) ?? ""
                        if head.hasPrefix("GET") {
                            self.respond(conn, html: Self.uploadPage)
                            return
                        }
                        // POST multipart：等收齐 Content-Length
                        var length = 0
                        for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                            length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                        let bodyStart = headEnd.upperBound
                        if buffer.count - bodyStart >= length {
                            let body = buffer[bodyStart..<(bodyStart + length)]
                            let n = self.saveMultipart(Data(body), head: head, lib: lib)
                            self.received += n
                            self.respond(conn, html: "<meta charset=utf-8><body style='font-family:sans-serif;text-align:center;padding:40px'><h2>已收到 \(n) 个文件</h2><p>回 App 曲库看看</p><a href='/'>继续传</a></body>")
                            return
                        }
                    }
                    if done { conn.cancel(); return }
                    recv()
                }
            }
        }
        recv()
    }
    private func respond(_ conn: NWConnection, html: String) {
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n" + html
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }
    private func saveMultipart(_ body: Data, head: String, lib: Library) -> Int {
        guard let bRange = head.range(of: "boundary=") else { return 0 }
        let boundary = String(head[bRange.upperBound...]).components(separatedBy: "\r\n")[0]
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let sep = Data(("--" + boundary).utf8)
        var count = 0
        var rest = body
        while let r = rest.range(of: sep) {
            let part = rest[..<r.lowerBound]
            rest = rest[r.upperBound...]
            guard let headEnd = part.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let phead = String(data: part[..<headEnd.lowerBound], encoding: .utf8) ?? ""
            guard let fr = phead.range(of: "filename=\"") else { continue }
            let fname = String(phead[fr.upperBound...]).components(separatedBy: "\"")[0]
            if fname.isEmpty { continue }
            var content = Data(part[headEnd.upperBound...])
            if content.suffix(2) == Data("\r\n".utf8) { content = content.dropLast(2) }
            let dest = lib.dir.appendingPathComponent((fname as NSString).lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            if (try? content.write(to: dest)) != nil {
                count += 1
                Task { await lib.addFile(at: dest, copy: false) }
            }
        }
        return count
    }
    static let uploadPage = """
    <meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>
    <body style='font-family:sans-serif;text-align:center;padding:40px;background:#14102e;color:#fff'>
    <h2>贤哲音乐 · Wi-Fi 传歌</h2><p>选音乐文件（可多选，含 .lrc 歌词），点上传</p>
    <form method=POST enctype=multipart/form-data>
    <input type=file name=f multiple accept='.mp3,.m4a,.flac,.wav,.aac,.lrc' style='margin:20px'>
    <br><button style='font-size:18px;padding:12px 36px;border-radius:24px;border:0;background:#6a5cff;color:#fff'>上传到曲库</button>
    </form></body>
    """
}

// MARK: - 背景与玻璃
struct AuroraBackground: View {
    var tint: Color = .purple
    var body: some View {
        ZStack {
            Color(red: 0.05, green: 0.04, blue: 0.13).ignoresSafeArea()
            Circle().fill(tint.opacity(0.45)).frame(width: 420).blur(radius: 110).offset(x: -130, y: -280)
            Circle().fill(Color.blue.opacity(0.4)).frame(width: 380).blur(radius: 120).offset(x: 150, y: 60)
            Circle().fill(Color.pink.opacity(0.22)).frame(width: 320).blur(radius: 130).offset(x: -90, y: 330)
        }
    }
}
struct GlassCard: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(.white.opacity(0.16), lineWidth: 0.8))
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }
}
extension View { func glassCard() -> some View { modifier(GlassCard()) } }

func fmt(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "0:00" }
    return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
}
func coverColor(_ name: String) -> Color {
    let hues: [Color] = [.purple, .blue, .pink, .orange, .teal, .indigo, .mint]
    return hues[abs(name.hashValue) % hues.count]
}

// MARK: - 液态玻璃标签栏（复用 TVTools 手感，药丸不溢出）
struct LiquidTabBar: View {
    @Binding var tab: Int
    private let items = [("曲库", "music.note.list"), ("歌手", "person.fill"), ("专辑", "square.stack.fill"),
                         ("播放", "play.circle.fill"), ("更多", "ellipsis")]
    @State private var dragX: CGFloat? = nil
    @State private var hover: Int? = nil
    @State private var stretch: CGFloat = 1
    @State private var pressed = false
    @State private var sliding = false
    private let pad: CGFloat = 6
    private let barHeight: CGFloat = 62
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let itemW = (w - pad * 2) / CGFloat(items.count)
            let active = hover ?? tab
            let pillBaseW = itemW - 4
            let pillScaleX = stretch * (pressed ? 1.06 : 1)
            let pillHalf = pillBaseW * pillScaleX / 2
            let minCenter = pad + 2 + pillHalf
            let maxCenter = w - pad - 2 - pillHalf
            let pillCenter: CGFloat = {
                let raw = dragX ?? (pad + itemW * (CGFloat(tab) + 0.5))
                return min(max(raw, minCenter), max(minCenter, maxCenter))
            }()
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(LinearGradient(colors: [.blue.opacity(0.85), .purple.opacity(0.85)], startPoint: .leading, endPoint: .trailing))
                    .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 0.7))
                    .shadow(color: .blue.opacity(0.5), radius: 10, y: 4)
                    .frame(width: pillBaseW, height: barHeight - pad * 2)
                    .scaleEffect(x: pillScaleX, y: pressed ? 1.12 : (dragX == nil ? 1 : 1.07))
                    .offset(x: pillCenter - pillBaseW / 2)
                    .animation(dragX == nil ? .spring(response: 0.35, dampingFraction: 0.8)
                                            : .spring(response: 0.16, dampingFraction: 0.86), value: pillCenter)
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        VStack(spacing: 3) {
                            Image(systemName: item.1).font(.system(size: 19, weight: .semibold))
                            Text(item.0).font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(active == i ? .white : .white.opacity(0.45))
                        .scaleEffect(active == i && dragX != nil ? 1.1 : 1)
                        .frame(width: itemW, height: barHeight)
                        .contentShape(Rectangle())
                    }
                }
            }
            .frame(width: w, height: barHeight)
            .scaleEffect(pressed ? 1.015 : 1)
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: pressed)
            .modifier(TabBarGlass())
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !pressed { pressed = true; UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.55) }
                    if abs(value.translation.width) > 7 { sliding = true }
                    guard sliding else { return }
                    let idx = index(at: value.location.x, itemW: itemW)
                    if hover != nil, hover != idx { UISelectionFeedbackGenerator().selectionChanged() }
                    hover = idx; dragX = value.location.x
                    stretch = 1.08 + min(abs(value.velocity.width) / 4000, 0.14)
                }
                .onEnded { value in
                    let landing = sliding ? value.predictedEndLocation.x : value.location.x
                    let idx = index(at: landing, itemW: itemW)
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        tab = idx; dragX = nil; hover = nil; stretch = 1; pressed = false; sliding = false
                    }
                })
        }
        .frame(height: barHeight)
        .padding(.horizontal, 16).padding(.bottom, 8).padding(.top, 4)
    }
    private func index(at x: CGFloat, itemW: CGFloat) -> Int {
        min(max(Int((x - pad) / itemW), 0), items.count - 1)
    }
}
struct TabBarGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
                .overlay(Capsule().stroke(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.05)],
                    startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var lib = Library()
    @StateObject private var player = Player()
    @StateObject private var wifi = WifiServer()
    @State private var tab = 0
    @State private var search = ""
    @State private var showImporter = false
    @State private var showAppreciation = false
    @State private var eqPreset = "原声"
    @Environment(\.scenePhase) private var scenePhase

    var filtered: [Song] {
        search.isEmpty ? lib.songs : lib.songs.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.artist.localizedCaseInsensitiveContains(search)
        }
    }
    var body: some View {
        ZStack {
            AuroraBackground(tint: player.current.map { coverColor($0.title) } ?? .purple)
            VStack(spacing: 0) {
                header
                ZStack {
                    page(0) { libraryTab }
                    page(1) { groupTab(key: \.artist, icon: "person.fill") }
                    page(2) { groupTab(key: \.album, icon: "square.stack.fill") }
                    page(3) { playerTab }
                    page(4) { moreTab }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if player.current != nil && tab != 3 { miniPlayer }
                LiquidTabBar(tab: $tab)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { player.library = lib; wifi.library = lib }
        .onOpenURL { url in lib.importURLs([url]); tab = 0 }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.audio, UTType(filenameExtension: "lrc") ?? .data],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { lib.importURLs(urls) }
        }
        .fullScreenCover(isPresented: $showAppreciation) { AppreciationView() }
    }
    func page<V: View>(_ i: Int, @ViewBuilder _ content: () -> V) -> some View {
        content().opacity(tab == i ? 1 : 0).allowsHitTesting(tab == i)
    }
    var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("贤哲音乐").font(.system(size: 26, weight: .bold)).foregroundStyle(.white)
                Text("纯本地播放 · 无广告").font(.caption).foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Button { showImporter = true } label: {
                Image(systemName: "plus").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 40, height: 40).background(.white.opacity(0.12), in: Circle())
            }
        }.padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 6)
    }
    // 曲库
    var libraryTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
                    TextField("搜索歌曲 / 歌手", text: $search).foregroundStyle(.white).autocorrectionDisabled()
                }.padding(13).glassCard()
                if !lib.songs.filter({ $0.favorite }).isEmpty {
                    sectionTitle("收藏")
                    ForEach(lib.songs.filter { $0.favorite }) { songRow($0, in: lib.songs.filter { $0.favorite }) }
                }
                let recent = lib.songs.filter { $0.lastPlayed != nil }
                    .sorted { ($0.lastPlayed ?? .distantPast) > ($1.lastPlayed ?? .distantPast) }.prefix(5)
                if !recent.isEmpty {
                    sectionTitle("最近播放")
                    ForEach(Array(recent)) { songRow($0, in: Array(recent)) }
                }
                sectionTitle("全部歌曲（\(filtered.count)）")
                if filtered.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "music.note").font(.system(size: 44)).foregroundStyle(.white.opacity(0.35))
                        Text("曲库是空的").foregroundStyle(.white)
                        Text("点右上角 + 从“文件”App 导入，或去“更多”开 Wi-Fi 传歌")
                            .font(.caption).foregroundStyle(.white.opacity(0.55)).multilineTextAlignment(.center)
                        Button("导入音乐") { showImporter = true }
                            .padding(.horizontal, 22).padding(.vertical, 10)
                            .background(LinearGradient(colors: [.blue, .purple], startPoint: .leading, endPoint: .trailing), in: Capsule())
                            .foregroundStyle(.white)
                    }.padding(26).glassCard()
                }
                ForEach(filtered) { songRow($0, in: filtered) }
            }.padding(16)
        }
    }
    func sectionTitle(_ t: String) -> some View {
        HStack { Text(t).font(.headline).foregroundStyle(.white); Spacer() }
    }
    func songRow(_ song: Song, in list: [Song]) -> some View {
        HStack(spacing: 12) {
            coverView(song, size: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title).foregroundStyle(player.current?.id == song.id ? .cyan : .white).lineLimit(1)
                Text("\(song.artist) · \(song.album)").font(.caption).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
            }
            Spacer()
            if player.current?.id == song.id && player.isPlaying {
                Image(systemName: "waveform").foregroundStyle(.cyan)
            }
            Text(fmt(song.duration)).font(.caption).foregroundStyle(.white.opacity(0.45))
            Button { lib.toggleFavorite(song) } label: {
                Image(systemName: song.favorite ? "heart.fill" : "heart")
                    .foregroundStyle(song.favorite ? .pink : .white.opacity(0.4))
            }
        }
        .padding(10).glassCard()
        .contentShape(Rectangle())
        .onTapGesture { player.play(song: song, in: list); tab = 3 }
        .contextMenu {
            Button("收藏 / 取消收藏") { lib.toggleFavorite(song) }
            Button("从曲库删除", role: .destructive) { lib.delete(song) }
        }
    }
    func coverView(_ song: Song, size: CGFloat) -> some View {
        Group {
            if let img = lib.covers[song.id] {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [coverColor(song.title), coverColor(song.artist)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").foregroundStyle(.white.opacity(0.9))
                        .font(.system(size: size * 0.38, weight: .semibold))
                }
            }
        }.frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
    // 歌手 / 专辑分组
    func groupTab(key: KeyPath<Song, String>, icon: String) -> some View {
        let groups = Dictionary(grouping: lib.songs) { $0[keyPath: key] }
            .sorted { $0.key < $1.key }
        return ScrollView {
            VStack(spacing: 14) {
                if groups.isEmpty {
                    Text("还没有歌曲，先导入吧").foregroundStyle(.white.opacity(0.6)).padding(.top, 60)
                }
                ForEach(groups, id: \.key) { name, songs in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: icon).foregroundStyle(coverColor(name))
                            Text(name).font(.headline).foregroundStyle(.white)
                            Text("\(songs.count) 首").font(.caption).foregroundStyle(.white.opacity(0.5))
                            Spacer()
                            Button { if let f = songs.first { player.play(song: f, in: songs); tab = 3 } } label: {
                                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.cyan)
                            }
                        }
                        ForEach(songs) { songRow($0, in: songs) }
                    }
                }
            }.padding(16)
        }
    }
    // 迷你播放器
    var miniPlayer: some View {
        HStack(spacing: 12) {
            if let cur = player.current {
                coverView(cur, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cur.title).foregroundStyle(.white).lineLimit(1)
                    Text(cur.artist).font(.caption).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                }
                Spacer()
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3).foregroundStyle(.white)
                }
                Button { player.next() } label: {
                    Image(systemName: "forward.fill").foregroundStyle(.white)
                }
            }
        }.padding(10).glassCard().padding(.horizontal, 16)
            .onTapGesture { tab = 3 }
    }
    // 播放页
    var playerTab: some View {
        ScrollView {
            VStack(spacing: 18) {
                if let cur = player.current {
                    coverView(cur, size: 280)
                        .shadow(color: coverColor(cur.title).opacity(0.6), radius: 40, y: 16)
                        .scaleEffect(player.isPlaying ? 1 : 0.94)
                        .animation(.spring(response: 0.5, dampingFraction: 0.8), value: player.isPlaying)
                        .padding(.top, 12)
                    VStack(spacing: 4) {
                        Text(cur.title).font(.title2.bold()).foregroundStyle(.white).multilineTextAlignment(.center)
                        Text("\(cur.artist) · \(cur.album)").foregroundStyle(.white.opacity(0.6))
                    }
                    lyricsView(cur)
                    VStack(spacing: 6) {
                        Slider(value: Binding(get: { player.time }, set: { player.seek($0) }),
                               in: 0...max(cur.duration, 1))
                            .tint(.cyan)
                        HStack {
                            Text(fmt(player.time)); Spacer(); Text(fmt(cur.duration))
                        }.font(.caption).foregroundStyle(.white.opacity(0.55))
                    }
                    HStack(spacing: 34) {
                        Button { cycleMode() } label: {
                            VStack(spacing: 2) {
                                Image(systemName: modeIcon).font(.title3)
                                Text(player.mode.rawValue).font(.caption2)
                            }.foregroundStyle(.white.opacity(0.8))
                        }
                        Button { player.prev() } label: {
                            Image(systemName: "backward.fill").font(.system(size: 34)).foregroundStyle(.white)
                        }
                        Button { player.toggle() } label: {
                            Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 72))
                                .foregroundStyle(LinearGradient(colors: [.cyan, .purple], startPoint: .top, endPoint: .bottom))
                        }
                        Button { player.next() } label: {
                            Image(systemName: "forward.fill").font(.system(size: 34)).foregroundStyle(.white)
                        }
                        Button { lib.toggleFavorite(cur) } label: {
                            Image(systemName: cur.favorite || (lib.songs.first { $0.id == cur.id }?.favorite ?? false) ? "heart.fill" : "heart")
                                .font(.title3).foregroundStyle(.pink)
                        }
                    }
                    HStack(spacing: 12) {
                        Text("倍速").font(.caption).foregroundStyle(.white.opacity(0.6))
                        ForEach([Float(0.75), 1.0, 1.25, 1.5], id: \.self) { r in
                            Button(String(format: "%.2gx", r)) { player.setRate(r) }
                                .font(.caption).padding(.horizontal, 12).padding(.vertical, 6)
                                .background(player.rate == r ? Color.cyan.opacity(0.7) : .white.opacity(0.1), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill").foregroundStyle(.white.opacity(0.6))
                        Slider(value: Binding(get: { Double(player.volume) }, set: { player.setVolume(Float($0)) }), in: 0...1)
                            .tint(.purple)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.white.opacity(0.6))
                    }
                    queueView
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "play.circle").font(.system(size: 64)).foregroundStyle(.white.opacity(0.35))
                        Text("还没播放").foregroundStyle(.white)
                        Text("去曲库点一首歌").font(.caption).foregroundStyle(.white.opacity(0.55))
                    }.padding(.top, 120)
                }
            }.padding(20)
        }
    }
    var modeIcon: String {
        switch player.mode {
        case .order: return "arrow.right"
        case .shuffle: return "shuffle"
        case .repeatOne: return "repeat.1"
        case .repeatAll: return "repeat"
        }
    }
    func cycleMode() {
        let all = PlayMode.allCases
        let i = all.firstIndex(of: player.mode) ?? 0
        player.mode = all[(i + 1) % all.count]
    }
    func lyricsView(_ cur: Song) -> some View {
        let lines = lib.lyrics(for: cur)
        let active = lines.lastIndex(where: { $0.time <= player.time }) ?? -1
        return Group {
            if lines.isEmpty {
                Text("无歌词 · 导入同名 .lrc 文件即可滚动显示")
                    .font(.caption).foregroundStyle(.white.opacity(0.45))
                    .padding(14).glassCard()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                                Text(line.text)
                                    .font(i == active ? .headline : .subheadline)
                                    .foregroundStyle(i == active ? .cyan : .white.opacity(0.5))
                                    .multilineTextAlignment(.center)
                                    .id(i)
                            }
                        }.padding(.vertical, 30)
                    }
                    .frame(height: 170)
                    .onChange(of: active) { _, v in
                        withAnimation { proxy.scrollTo(v, anchor: .center) }
                    }
                }.padding(.horizontal, 8).glassCard()
            }
        }
    }
    var queueView: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("播放队列（\(player.queue.count)）")
            ForEach(player.queue) { songRow($0, in: player.queue) }
        }
    }
    // 更多
    var moreTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle("导入音乐（三条通道）")
                    Button { showImporter = true } label: {
                        Label("从“文件”App 导入", systemImage: "folder.fill")
                            .frame(maxWidth: .infinity).padding(13)
                            .background(LinearGradient(colors: [.blue, .purple], startPoint: .leading, endPoint: .trailing), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Wi-Fi 传歌").foregroundStyle(.white)
                            Text(wifi.running ? "同一 Wi-Fi 浏览器打开 \(wifi.address) 上传" : "电脑/另一台手机浏览器批量上传")
                                .font(.caption).foregroundStyle(.white.opacity(0.55))
                            if wifi.received > 0 {
                                Text("已收到 \(wifi.received) 个文件").font(.caption).foregroundStyle(.cyan)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(get: { wifi.running }, set: { _ in wifi.toggle() }))
                            .labelsHidden()
                    }
                    Text("分享导入：在微信/文件等 App 里打开音频文件，选“用贤哲音乐打开”，自动入库。")
                        .font(.caption).foregroundStyle(.white.opacity(0.6))
                    Text("注意：Apple Music 下载的歌有版权保护，导不进来。把 MP3 / FLAC 等文件放进“文件”App，或用 Wi-Fi 传。纯本地播放，不接任何在线曲库。")
                        .font(.caption).foregroundStyle(.orange.opacity(0.9))
                }.padding(16).glassCard()

                VStack(alignment: .leading, spacing: 12) {
                    sectionTitle("睡眠定时")
                    HStack(spacing: 10) {
                        ForEach([0, 15, 30, 60], id: \.self) { m in
                            Button(m == 0 ? "关闭" : "\(m)分钟") { player.setSleep(minutes: m) }
                                .font(.caption).padding(.horizontal, 14).padding(.vertical, 8)
                                .background(player.sleepMinutes == m ? Color.purple.opacity(0.8) : .white.opacity(0.1), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    sectionTitle("均衡器预设")
                    HStack(spacing: 10) {
                        ForEach(["原声", "低音", "人声", "流行"], id: \.self) { p in
                            Button(p) { eqPreset = p }
                                .font(.caption).padding(.horizontal, 14).padding(.vertical, 8)
                                .background(eqPreset == p ? Color.cyan.opacity(0.7) : .white.opacity(0.1), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    Text("限制说明：系统播放器不开放均衡器接口，预设仅记录偏好，实际音效请在系统设置或耳机里调。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }.padding(16).glassCard()

                Button { showAppreciation = true } label: {
                    HStack {
                        Image(systemName: "heart.fill").foregroundStyle(.pink)
                        Text("赞赏支持").foregroundStyle(.white)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.4))
                    }.padding(16).glassCard()
                }
                VStack(alignment: .leading, spacing: 6) {
                    sectionTitle("关于")
                    Text("贤哲音乐 iOS版 · 版本 1.0").foregroundStyle(.white)
                    Text("开发者：贤哲").foregroundStyle(.white.opacity(0.7))
                    Text("干净无广告，纯本地播放。曲库共 \(lib.songs.count) 首。")
                        .font(.caption).foregroundStyle(.white.opacity(0.55))
                }.padding(16).glassCard()
            }.padding(16)
        }
    }
}

struct AppreciationView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false
    var body: some View {
        ZStack {
            AuroraBackground()
            VStack(spacing: 18) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").foregroundStyle(.white)
                            .frame(width: 38, height: 38).background(.white.opacity(0.12), in: Circle())
                    }
                }
                Text("赞赏支持").font(.title2.bold()).foregroundStyle(.white)
                Text("觉得好用，请开发者喝杯咖啡").foregroundStyle(.white.opacity(0.65))
                Image("Appreciation").resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(.horizontal, 24)
                Button(saved ? "已保存到相册" : "保存赞赏码到相册") {
                    if let img = UIImage(named: "Appreciation") {
                        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                        saved = true
                    }
                }
                .padding(.horizontal, 26).padding(.vertical, 12)
                .background(LinearGradient(colors: [.blue, .purple], startPoint: .leading, endPoint: .trailing), in: Capsule())
                .foregroundStyle(.white)
                Text("开发者：贤哲").font(.caption).foregroundStyle(.white.opacity(0.5))
                Spacer()
            }.padding(20)
        }.preferredColorScheme(.dark)
    }
}
