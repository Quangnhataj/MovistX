import Cocoa
import WebKit

final class MovistCatalogView: NSView, WKScriptMessageHandler, WKNavigationDelegate {
    private let webView: WKWebView
    private var isPageLoaded = false
    private var pendingRecents: [String] = []
    private var pendingResume: (available: Bool, title: String) = (false, "")

    var onPlayCatalogStream: ((_ stream: RankedStream, _ imdbId: String, _ mediaType: String, _ videoId: String, _ displayTitle: String) -> Void)?
    var onPlayURL: ((String) -> Void)?
    var onOpenFile: (() -> Void)?
    var onResumePlayback: (() -> Void)?
    var onCleanCache: (() -> Void)?

    override init(frame frameRect: NSRect) {
        let ucc = WKUserContentController()
        let config = WKWebViewConfiguration()
        config.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.setValue(false, forKey: "drawsBackground")
        wv.translatesAutoresizingMaskIntoConstraints = false
        self.webView = wv

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.043, green: 0.047, blue: 0.067, alpha: 1.0).cgColor

        ucc.add(self, name: "movistx")
        wv.navigationDelegate = self
        addSubview(wv)

        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: topAnchor),
            wv.bottomAnchor.constraint(equalTo: bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        wv.loadHTMLString(Self.buildHTML(), baseURL: URL(string: "https://movistx.local/"))
        reloadRecents()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "movistx")
    }

    func reloadRecents() {
        let list = UserDefaults.standard.stringArray(forKey: MovistWelcomeCard.recentKey) ?? []
        pendingRecents = list
        if isPageLoaded {
            pushJSONToJS(fn: "window.mxSetRecents", encodable: list)
        }
    }

    func setResumeAvailable(_ available: Bool, title: String) {
        pendingResume = (available, title)
        if isPageLoaded {
            let safeTitle = Self.jsEscape(title)
            webView.evaluateJavaScript("window.mxSetResume(\(available ? "true" : "false"), \(safeTitle));", completionHandler: nil)
        }
    }

    func setStreamLoadingError(_ message: String) {
        if isPageLoaded {
            let safeMsg = Self.jsEscape(message)
            webView.evaluateJavaScript("window.mxShowError(\(safeMsg));", completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isPageLoaded = true
        pushJSONToJS(fn: "window.mxSetRecents", encodable: pendingRecents)
        let safeTitle = Self.jsEscape(pendingResume.title)
        webView.evaluateJavaScript("window.mxSetResume(\(pendingResume.available ? "true" : "false"), \(safeTitle));", completionHandler: nil)
        loadCatalog(type: "movie")
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        switch action {
        case "loadCatalog":
            let type = (body["type"] as? String) ?? "movie"
            loadCatalog(type: type)
        case "search":
            let query = (body["query"] as? String) ?? ""
            CatalogService.shared.searchCatalog(query: query) { [weak self] result in
                switch result {
                case .success(let items):
                    self?.pushJSONToJS(fn: "window.mxSetGrid", encodable: items)
                case .failure(let err):
                    self?.webView.evaluateJavaScript("window.mxSetGridError(\(Self.jsEscape(err.localizedDescription)));", completionHandler: nil)
                }
            }
        case "loadDetail":
            let type = (body["type"] as? String) ?? "movie"
            let id = (body["id"] as? String) ?? ""
            CatalogService.shared.fetchDetail(type: type, id: id) { [weak self] result in
                switch result {
                case .success(let detail):
                    self?.pushJSONToJS(fn: "window.mxSetDetail", encodable: detail)
                case .failure(let err):
                    self?.webView.evaluateJavaScript("window.mxShowError(\(Self.jsEscape(err.localizedDescription)));", completionHandler: nil)
                }
            }
        case "loadStreams":
            let type = (body["type"] as? String) ?? "movie"
            let videoId = (body["videoId"] as? String) ?? ""
            CatalogService.shared.fetchStreams(type: type, videoId: videoId) { [weak self] result in
                switch result {
                case .success(let streams):
                    self?.pushJSONToJS(fn: "window.mxSetStreams", encodable: streams)
                case .failure(let err):
                    self?.webView.evaluateJavaScript("window.mxSetStreamsError(\(Self.jsEscape(err.localizedDescription)));", completionHandler: nil)
                }
            }
        case "playStream":
            guard let streamObj = body["stream"],
                  let data = try? JSONSerialization.data(withJSONObject: streamObj),
                  let stream = try? JSONDecoder().decode(RankedStream.self, from: data) else { return }
            let imdbId = (body["imdbId"] as? String) ?? ""
            let mediaType = (body["mediaType"] as? String) ?? "movie"
            let videoId = (body["videoId"] as? String) ?? imdbId
            let displayTitle = (body["displayTitle"] as? String) ?? stream.filename
            onPlayCatalogStream?(stream, imdbId, mediaType, videoId, displayTitle)
        case "playURL":
            if let target = body["url"] as? String, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onPlayURL?(target)
            }
        case "openFile":
            onOpenFile?()
        case "resume":
            onResumePlayback?()
        case "cleanCache":
            onCleanCache?()
        default:
            break
        }
    }

    private func loadCatalog(type: String) {
        CatalogService.shared.fetchCatalog(type: type) { [weak self] result in
            switch result {
            case .success(let items):
                self?.pushJSONToJS(fn: "window.mxSetGrid", encodable: items)
            case .failure(let err):
                self?.webView.evaluateJavaScript("window.mxSetGridError(\(Self.jsEscape(err.localizedDescription)));", completionHandler: nil)
            }
        }
    }

    private func pushJSONToJS<T: Encodable>(fn: String, encodable: T) {
        guard isPageLoaded,
              let data = try? JSONEncoder().encode(encodable),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("\(fn)(\(json));", completionHandler: nil)
    }

    private static func jsEscape(_ str: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [str]),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2 else { return "\"\"" }
        return String(arrStr.dropFirst().dropLast())
    }

    // MARK: - Embedded Apple TV+ Dark-Glass Web UI

    private static func buildHTML() -> String {
        return """
        <!doctype html>
        <html lang="vi">
        <head>
        <meta charset="utf-8">
        <style>
          :root {
            --bg: #0b0d12;
            --card: #141822;
            --card-hover: #1b2130;
            --border: rgba(255,255,255,0.09);
            --text: #f3f5f8;
            --muted: #98a2b3;
            --accent: #3b82f6;
            --green: #22c55e;
            --amber: #f59e0b;
            --cyan: #38bdf8;
          }
          * { box-sizing: border-box; user-select: none; -webkit-font-smoothing: antialiased; }
          body {
            margin: 0; background: var(--bg); color: var(--text);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif;
            overflow-x: hidden;
          }
          .topbar {
            position: sticky; top: 0; z-index: 20;
            display: flex; align-items: center; gap: 14px;
            padding: 12px 22px 12px 84px;
            background: rgba(11, 13, 18, 0.86);
            backdrop-filter: blur(22px);
            border-bottom: 1px solid var(--border);
          }
          .brand { display: flex; align-items: center; gap: 8px; font-weight: 700; font-size: 16px; letter-spacing: -0.2px; }
          .brand-badge {
            font-size: 10.5px; font-weight: 600; padding: 3px 8px; border-radius: 999px;
            background: rgba(59,130,246,0.16); color: #93c5fd; border: 1px solid rgba(59,130,246,0.3);
          }
          .tabs { display: flex; gap: 4px; background: rgba(255,255,255,0.05); padding: 3px; border-radius: 10px; }
          .tab {
            border: 0; background: transparent; color: var(--muted);
            padding: 6px 13px; border-radius: 8px; font-size: 12.5px; font-weight: 600; cursor: pointer;
          }
          .tab.active { background: rgba(255,255,255,0.13); color: #fff; }
          .search-wrap { flex: 1; max-width: 340px; }
          .search {
            width: 100%; background: rgba(255,255,255,0.07); color: #fff;
            border: 1px solid var(--border); border-radius: 10px;
            padding: 7px 12px; font-size: 13px; outline: none; user-select: text;
          }
          .search:focus { border-color: rgba(59,130,246,0.65); background: rgba(255,255,255,0.1); }
          .actions { margin-left: auto; display: flex; gap: 8px; align-items: center; }
          .btn {
            border: 1px solid var(--border); background: rgba(255,255,255,0.07); color: #e5e7eb;
            padding: 6px 12px; border-radius: 9px; font-size: 12px; font-weight: 600; cursor: pointer;
          }
          .btn:hover { background: rgba(255,255,255,0.14); }
          .btn.primary { background: var(--accent); border-color: transparent; color: #fff; }
          .btn.primary:hover { background: #2563eb; }
          .btn.resume { background: rgba(34,197,94,0.18); border-color: rgba(34,197,94,0.45); color: #86efac; display: none; }

          .container { padding: 20px 24px 36px; }
          .grid {
            display: grid;
            grid-template-columns: repeat(auto-fill, minmax(156px, 1fr));
            gap: 18px;
          }
          .card {
            background: var(--card); border: 1px solid var(--border); border-radius: 12px;
            overflow: hidden; cursor: pointer; transition: transform .16s ease, border-color .16s ease;
          }
          .card:hover { transform: translateY(-3px) scale(1.015); border-color: rgba(255,255,255,0.28); background: var(--card-hover); }
          .poster-box { position: relative; aspect-ratio: 2/3; background: #161b26; overflow: hidden; }
          .poster-box img { width: 100%; height: 100%; object-fit: cover; display: block; }
          .rating-pill {
            position: absolute; top: 8px; right: 8px;
            background: rgba(10,12,18,0.82); backdrop-filter: blur(8px);
            border: 1px solid rgba(255,255,255,0.14);
            color: #fbbf24; font-size: 11px; font-weight: 700; padding: 2px 7px; border-radius: 999px;
          }
          .card-meta { padding: 10px 10px 11px; }
          .card-title {
            font-size: 13px; font-weight: 600; color: #f8fafc;
            white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
          }
          .card-sub { font-size: 11.5px; color: var(--muted); margin-top: 3px; }

          .recent-panel { max-width: 780px; margin: 12px auto; display: none; }
          .box {
            background: var(--card); border: 1px solid var(--border); border-radius: 14px;
            padding: 18px; margin-bottom: 16px;
          }
          .input-row { display: flex; gap: 8px; margin-top: 10px; }
          .url-input {
            flex: 1; background: rgba(255,255,255,0.06); border: 1px solid var(--border);
            color: #fff; padding: 9px 12px; border-radius: 10px; font-size: 13px; outline: none; user-select: text;
          }
          .recent-item {
            display: flex; align-items: center; justify-content: space-between;
            padding: 9px 12px; border-radius: 9px; margin-top: 6px;
            background: rgba(255,255,255,0.04); cursor: pointer; font-size: 12.5px;
          }
          .recent-item:hover { background: rgba(255,255,255,0.1); }
          .recent-item span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; max-width: 630px; }

          .modal-bg {
            position: fixed; inset: 0; z-index: 40; display: none;
            background: rgba(6,8,12,0.82); backdrop-filter: blur(18px);
            padding: 26px; overflow-y: auto;
          }
          .modal {
            max-width: 920px; margin: 0 auto; background: #121620;
            border: 1px solid rgba(255,255,255,0.12); border-radius: 18px; overflow: hidden;
          }
          .hero {
            position: relative; display: flex; gap: 20px; padding: 24px;
            background-size: cover; background-position: center;
          }
          .hero::before {
            content: ""; position: absolute; inset: 0;
            background: linear-gradient(180deg, rgba(18,22,32,0.68) 0%, #121620 100%);
          }
          .hero > * { position: relative; z-index: 1; }
          .hero-poster { width: 136px; height: 204px; border-radius: 10px; object-fit: cover; flex-shrink: 0; border: 1px solid rgba(255,255,255,0.16); }
          .hero-info { flex: 1; }
          .hero-title { font-size: 24px; font-weight: 700; margin: 0 0 6px; }
          .hero-sub { font-size: 12.5px; color: #cbd5e1; margin-bottom: 10px; }
          .hero-desc { font-size: 13px; color: #94a3b8; line-height: 1.48; max-height: 82px; overflow-y: auto; }
          .close-btn {
            position: absolute; top: 14px; right: 14px; z-index: 3;
            width: 32px; height: 32px; border-radius: 999px; border: 1px solid var(--border);
            background: rgba(15,18,26,0.85); color: #fff; font-size: 16px; cursor: pointer;
          }
          .modal-body { padding: 4px 24px 24px; }
          .ep-bar { display: none; gap: 10px; align-items: center; margin-bottom: 14px; flex-wrap: wrap; }
          .ep-select {
            background: rgba(255,255,255,0.08); color: #fff; border: 1px solid var(--border);
            padding: 6px 10px; border-radius: 8px; font-size: 12.5px; max-width: 380px;
          }
          .filters { display: flex; gap: 6px; flex-wrap: wrap; margin-bottom: 12px; }
          .pill {
            border: 1px solid var(--border); background: rgba(255,255,255,0.05); color: var(--muted);
            padding: 5px 11px; border-radius: 999px; font-size: 11.5px; font-weight: 600; cursor: pointer;
          }
          .pill.active { background: rgba(59,130,246,0.22); border-color: rgba(59,130,246,0.55); color: #bfdbfe; }
          .stream-list { display: flex; flex-direction: column; gap: 8px; max-height: 330px; overflow-y: auto; }
          .stream-row {
            display: flex; align-items: center; justify-content: space-between; gap: 12px;
            padding: 11px 14px; border-radius: 11px; border: 1px solid var(--border);
            background: rgba(255,255,255,0.035); cursor: pointer;
          }
          .stream-row:hover { background: rgba(255,255,255,0.09); border-color: rgba(255,255,255,0.24); }
          .stream-left { min-width: 0; flex: 1; }
          .stream-name { font-size: 12.5px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
          .stream-tags { display: flex; gap: 6px; flex-wrap: wrap; margin-top: 5px; }
          .tag { font-size: 11px; font-weight: 600; padding: 2px 7px; border-radius: 6px; background: rgba(255,255,255,0.07); color: #cbd5e1; }
          .tag.q-4k { background: rgba(168,85,247,0.22); color: #e9d5ff; }
          .tag.q-1080 { background: rgba(59,130,246,0.2); color: #bfdbfe; }
          .tag.good { background: rgba(34,197,94,0.18); color: #86efac; }
          .tag.warn { background: rgba(245,158,11,0.18); color: #fde68a; }
          .tag.cyan { background: rgba(56,189,248,0.18); color: #bae6fd; }
          .status-msg { padding: 26px; text-align: center; color: var(--muted); font-size: 13px; }
        </style>
        </head>
        <body>
          <div class="topbar">
            <div class="brand">MovistX <span class="brand-badge">Stream M2 · Tự xoá cache</span></div>
            <div class="tabs">
              <button class="tab active" id="tab-movie" onclick="switchTab('movie')">Phim lẻ</button>
              <button class="tab" id="tab-series" onclick="switchTab('series')">Phim bộ</button>
              <button class="tab" id="tab-recent" onclick="switchTab('recent')">Dán Magnet & Gần đây</button>
            </div>
            <div class="search-wrap">
              <input class="search" id="searchBox" placeholder="Tìm tên phim (ví dụ: Odyssey, Dune, Oppenheimer)…" oninput="onSearchInput()" onkeydown="if(event.key==='Enter') doSearchNow()">
            </div>
            <div class="actions">
              <button class="btn resume" id="resumeBtn" onclick="post({action:'resume'})">▶ Tiếp tục xem</button>
              <button class="btn" onclick="post({action:'openFile'})">Mở file</button>
              <button class="btn primary" onclick="switchTab('recent')">Dán Magnet / URL</button>
            </div>
          </div>

          <div class="container">
            <div id="gridStatus" class="status-msg">Đang tải kho phim…</div>
            <div id="grid" class="grid"></div>

            <div id="recentPanel" class="recent-panel">
              <div class="box">
                <div style="font-weight:700;font-size:15px">Dán link Magnet hoặc URL để phát ngay</div>
                <div style="font-size:12px;color:#94a3b8;margin-top:4px">
                  Dán link magnet hoặc URL phim — ưu tiên tải phần đầu thông minh, phát mượt và tự xoá sạch cache khi đóng app.
                </div>
                <div class="input-row">
                  <input class="url-input" id="manualUrl" placeholder="magnet:?xt=urn:btih:... hoặc http://..." onkeydown="if(event.key==='Enter') playManualUrl()">
                  <button class="btn primary" onclick="playManualUrl()">Phát ngay</button>
                  <button class="btn" onclick="post({action:'cleanCache'})">Dọn cache</button>
                </div>
              </div>
              <div class="box">
                <div style="font-weight:700;font-size:14px;margin-bottom:6px">Đã mở gần đây</div>
                <div id="recentList"></div>
              </div>
            </div>
          </div>

          <div class="modal-bg" id="modalBg" onclick="if(event.target.id==='modalBg') closeModal()">
            <div class="modal">
              <div class="hero" id="hero">
                <button class="close-btn" onclick="closeModal()">✕</button>
                <img class="hero-poster" id="heroPoster" src="">
                <div class="hero-info">
                  <h2 class="hero-title" id="heroTitle"></h2>
                  <div class="hero-sub" id="heroSub"></div>
                  <div class="hero-desc" id="heroDesc"></div>
                </div>
              </div>
              <div class="modal-body">
                <div class="ep-bar" id="epBar">
                  <select class="ep-select" id="seasonSel" onchange="onSeasonChange()"></select>
                  <select class="ep-select" id="episodeSel" onchange="onEpisodeChange()"></select>
                </div>
                <div class="filters" id="filterPills">
                  <button class="pill active" onclick="setFilter('rec', this)">Đề xuất</button>
                  <button class="pill" onclick="setFilter('all', this)">Tất cả</button>
                  <button class="pill" onclick="setFilter('4k', this)">4K HDR</button>
                  <button class="pill" onclick="setFilter('1080', this)">1080p</button>
                  <button class="pill" onclick="setFilter('light', this)">Nhẹ &lt;10 GB</button>
                </div>
                <div id="streamList" class="stream-list"></div>
              </div>
            </div>
          </div>

        <script>
          let currentTab = 'movie';
          let searchTimer = null;
          let currentDetail = null;
          let currentStreams = [];
          let currentFilter = 'rec';
          let currentVideoId = '';

          function post(obj) { window.webkit.messageHandlers.movistx.postMessage(obj); }
          function esc(s) { return String(s||'').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }

          function switchTab(tab) {
            currentTab = tab;
            document.querySelectorAll('.tab').forEach(b => b.classList.remove('active'));
            const el = document.getElementById('tab-' + tab);
            if (el) el.classList.add('active');
            const isRecent = (tab === 'recent');
            document.getElementById('grid').style.display = isRecent ? 'none' : 'grid';
            document.getElementById('gridStatus').style.display = isRecent ? 'none' : 'block';
            document.getElementById('recentPanel').style.display = isRecent ? 'block' : 'none';
            if (!isRecent) {
              document.getElementById('grid').innerHTML = '';
              document.getElementById('gridStatus').textContent = 'Đang tải kho phim…';
              post({ action: 'loadCatalog', type: tab });
            }
          }

          function onSearchInput() {
            clearTimeout(searchTimer);
            const q = document.getElementById('searchBox').value.trim();
            if (!q) { switchTab(currentTab === 'recent' ? 'movie' : currentTab); return; }
            searchTimer = setTimeout(doSearchNow, 380);
          }

          function doSearchNow() {
            const q = document.getElementById('searchBox').value.trim();
            if (!q) return;
            document.getElementById('recentPanel').style.display = 'none';
            document.getElementById('grid').style.display = 'grid';
            document.getElementById('gridStatus').style.display = 'block';
            document.getElementById('gridStatus').textContent = 'Đang tìm "' + q + '"…';
            document.getElementById('grid').innerHTML = '';
            post({ action: 'search', query: q });
          }

          window.mxSetGrid = function(items) {
            const grid = document.getElementById('grid');
            const st = document.getElementById('gridStatus');
            if (!items || !items.length) {
              grid.innerHTML = '';
              st.style.display = 'block';
              st.textContent = 'Không tìm thấy phim phù hợp.';
              return;
            }
            st.style.display = 'none';
            grid.innerHTML = items.map(it => `
              <div class="card" onclick='openItem(${JSON.stringify(it.type)}, ${JSON.stringify(it.id)})'>
                <div class="poster-box">
                  ${it.poster ? `<img loading="lazy" src="${esc(it.poster)}">` : ''}
                  ${it.rating ? `<div class="rating-pill">★ ${esc(it.rating)}</div>` : ''}
                </div>
                <div class="card-meta">
                  <div class="card-title">${esc(it.name)}</div>
                  <div class="card-sub">${esc(it.year || (it.type === 'series' ? 'Phim bộ' : 'Phim lẻ'))}</div>
                </div>
              </div>
            `).join('');
          };

          window.mxSetGridError = function(msg) {
            document.getElementById('gridStatus').style.display = 'block';
            document.getElementById('gridStatus').textContent = 'Lỗi tải danh sách: ' + msg;
          };

          function openItem(type, id) {
            document.getElementById('modalBg').style.display = 'block';
            document.getElementById('heroTitle').textContent = 'Đang tải thông tin…';
            document.getElementById('heroSub').textContent = '';
            document.getElementById('heroDesc').textContent = '';
            document.getElementById('heroPoster').src = '';
            document.getElementById('epBar').style.display = 'none';
            document.getElementById('streamList').innerHTML = '<div class="status-msg">Đang tìm link nhanh nhất…</div>';
            post({ action: 'loadDetail', type, id });
          }

          function closeModal() { document.getElementById('modalBg').style.display = 'none'; }

          window.mxSetDetail = function(detail) {
            currentDetail = detail;
            const it = detail.item;
            document.getElementById('hero').style.backgroundImage = detail.background ? `url('${detail.background}')` : 'none';
            document.getElementById('heroPoster').src = it.poster || '';
            document.getElementById('heroTitle').textContent = it.name;
            const parts = [it.year, it.rating ? '★ ' + it.rating : '', detail.runtime, (it.genres||[]).slice(0,3).join(' · ')].filter(Boolean);
            document.getElementById('heroSub').textContent = parts.join('  •  ');
            document.getElementById('heroDesc').textContent = it.description || '';

            const epBar = document.getElementById('epBar');
            if (it.type === 'series' && detail.episodes && detail.episodes.length) {
              epBar.style.display = 'flex';
              const seasons = [...new Set(detail.episodes.map(e => e.season))];
              document.getElementById('seasonSel').innerHTML = seasons.map(s => `<option value="${s}">Phần ${s}</option>`).join('');
              populateEpisodes(seasons[0]);
            } else {
              epBar.style.display = 'none';
              currentVideoId = it.id;
              post({ action: 'loadStreams', type: it.type, videoId: it.id });
            }
          };

          function populateEpisodes(seasonNum) {
            const eps = (currentDetail.episodes || []).filter(e => e.season == seasonNum);
            document.getElementById('episodeSel').innerHTML = eps.map(e => `<option value="${esc(e.id)}">Tập ${e.episode}: ${esc(e.name)}</option>`).join('');
            if (eps.length) {
              currentVideoId = eps[0].id;
              document.getElementById('streamList').innerHTML = '<div class="status-msg">Đang tìm link cho tập này…</div>';
              post({ action: 'loadStreams', type: 'series', videoId: currentVideoId });
            }
          }
          function onSeasonChange() { populateEpisodes(document.getElementById('seasonSel').value); }
          function onEpisodeChange() {
            currentVideoId = document.getElementById('episodeSel').value;
            document.getElementById('streamList').innerHTML = '<div class="status-msg">Đang tìm link cho tập này…</div>';
            post({ action: 'loadStreams', type: 'series', videoId: currentVideoId });
          }

          window.mxSetStreams = function(streams) {
            currentStreams = streams || [];
            renderStreams();
          };
          window.mxSetStreamsError = function(msg) {
            document.getElementById('streamList').innerHTML = '<div class="status-msg">Không lấy được link: ' + esc(msg) + '</div>';
          };
          window.mxShowError = function(msg) {
            document.getElementById('streamList').innerHTML = '<div class="status-msg">' + esc(msg) + '</div>';
          };

          function setFilter(f, btn) {
            currentFilter = f;
            document.querySelectorAll('#filterPills .pill').forEach(p => p.classList.remove('active'));
            if (btn) btn.classList.add('active');
            renderStreams();
          }

          function renderStreams() {
            const list = document.getElementById('streamList');
            let filtered = currentStreams;
            if (currentFilter === 'rec') {
              const recs = currentStreams.filter(s => s.isRecommended || s.isM2Optimal);
              filtered = recs.length ? recs : currentStreams.slice(0, 6);
            } else if (currentFilter === '4k') {
              filtered = currentStreams.filter(s => s.quality.startsWith('4K'));
            } else if (currentFilter === '1080') {
              filtered = currentStreams.filter(s => s.quality === '1080p');
            } else if (currentFilter === 'light') {
              filtered = currentStreams.filter(s => s.sizeGB > 0 && s.sizeGB <= 10.0);
            }
            if (!filtered.length) {
              list.innerHTML = '<div class="status-msg">Không có link trong bộ lọc này — thử bấm "Tất cả".</div>';
              return;
            }
            list.innerHTML = filtered.map((s, i) => {
              const qCls = s.quality.startsWith('4K') ? 'q-4k' : 'q-1080';
              const seedCls = s.seeders >= 100 ? 'good' : (s.seeders >= 30 ? 'warn' : '');
              const subBadge = s.hasLikelyEnSub ? `<span class="tag good">🔤 Có Sub Anh</span>` : `<span class="tag cyan">🌐 Tự nạp Sub Anh</span>`;
              const codecBadge = s.codec === 'AV1' ? `<span class="tag warn">⚠️ AV1</span>` : (s.codec ? `<span class="tag">⚡ M2 ${esc(s.codec)}</span>` : '');
              const recBadge = s.isRecommended ? `<span class="tag good">★ Mượt nhất</span>` : '';
              return `
                <div class="stream-row" onclick="pickStream(${currentStreams.indexOf(s)})">
                  <div class="stream-left">
                    <div class="stream-name">${esc(s.filename || s.title)}</div>
                    <div class="stream-tags">
                      <span class="tag ${qCls}">${esc(s.quality)}</span>
                      <span class="tag ${seedCls}">👤 ${s.seeders}</span>
                      <span class="tag">💾 ${esc(s.sizeLabel)}</span>
                      ${subBadge}${codecBadge}${recBadge}
                    </div>
                  </div>
                  <button class="btn primary" style="flex-shrink:0">Phát</button>
                </div>
              `;
            }).join('');
          }

          function pickStream(idx) {
            const s = currentStreams[idx];
            if (!s || !currentDetail) return;
            document.getElementById('streamList').innerHTML = '<div class="status-msg">Đang kết nối luồng phim…</div>';
            post({
              action: 'playStream',
              stream: s,
              imdbId: currentDetail.item.id,
              mediaType: currentDetail.item.type,
              videoId: currentVideoId || currentDetail.item.id,
              displayTitle: currentDetail.item.name
            });
          }

          function playManualUrl() {
            const val = document.getElementById('manualUrl').value.trim();
            if (!val) return;
            post({ action: 'playURL', url: val });
          }

          window.mxSetRecents = function(list) {
            const box = document.getElementById('recentList');
            if (!list || !list.length) {
              box.innerHTML = '<div style="color:#64748b;font-size:12.5px">Chưa có lịch sử gần đây.</div>';
              return;
            }
            box.innerHTML = list.map(item => `
              <div class="recent-item" onclick='post({action:"playURL", url:${JSON.stringify(item)}})'>
                <span>▶ ${esc(item)}</span>
                <span style="color:#60a5fa;font-size:11.5px">Mở lại</span>
              </div>
            `).join('');
          };

          window.mxSetResume = function(avail, title) {
            const btn = document.getElementById('resumeBtn');
            btn.style.display = avail ? 'inline-block' : 'none';
            if (avail && title) btn.textContent = '▶ Tiếp tục: ' + title.slice(0, 18);
          };
        </script>
        </body>
        </html>
        """
    }
}
