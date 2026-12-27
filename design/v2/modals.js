/* ==========================================================================
   Deadeye v2 Prototype — Layer 4: Cross-Cutting Modals & Shared State
   Provides working Bookmark (B) and Keyboard Shortcuts (⌘/) modals on every
   page, plus localStorage bookmark persistence between Replay and Library.
   ========================================================================== */

window.DEADEYE_MODALS = (function () {
  const STORAGE_KEY = 'deadeye-v2-bookmarks';

  const DEFAULT_BOOKMARKS = [
    { id: 1, map: 'dust2', mapName: 'Dust II', left: 'The One', right: 'MOUZ', sl: 13, sr: 11, date: 'Dec 11, 2026', round: 3, tick: 16862, player: 'Ax1Le', text: 'B Doors smoke gap — check flash timing before swinging' },
    { id: 2, map: 'dust2', mapName: 'Dust II', left: 'The One', right: 'MOUZ', sl: 13, sr: 11, date: 'Dec 11, 2026', round: 11, tick: 58410, player: 'nafany', text: 'Late catwalk lurk catches rotation from mid' },
    { id: 3, map: 'mirage', mapName: 'Mirage', left: 'Team Vitality', right: 'Natus Vincere', sl: 13, sr: 9, date: 'Dec 09, 2026', round: 8, tick: 41200, player: 'ZywOo', text: 'Connector double-peek trade spacing' }
  ];

  function loadBookmarks() {
    try {
      const raw = localStorage.getItem(STORAGE_KEY);
      if (raw) {
        const parsed = JSON.parse(raw);
        if (Array.isArray(parsed) && parsed.length > 0) return parsed;
      }
    } catch (_) {}
    return DEFAULT_BOOKMARKS.map(b => ({ ...b }));
  }

  function saveBookmarks(list) {
    try { localStorage.setItem(STORAGE_KEY, JSON.stringify(list)); } catch (_) {}
  }

  function addBookmark(item) {
    const list = loadBookmarks();
    const id = Math.max(0, ...list.map(b => b.id)) + 1;
    list.unshift({ id, ...item });
    saveBookmarks(list);
    return list;
  }

  function ensureStyles() {
    if (document.getElementById('de-modal-styles')) return;
    const style = document.createElement('style');
    style.id = 'de-modal-styles';
    style.textContent = `
      .de-modal-bg {
        position: absolute;
        inset: 0;
        background: rgba(5, 6, 8, 0.74);
        backdrop-filter: blur(4px);
        display: flex;
        align-items: center;
        justify-content: center;
        z-index: 60;
      }
      .de-modal-bg[hidden] { display: none; }
      .de-modal {
        width: min(460px, calc(100% - 32px));
        background: var(--bg-surface);
        border: 1px solid var(--border-control);
        border-radius: var(--radius-xl);
        box-shadow: var(--shadow-popover);
        padding: 18px 20px;
        display: flex;
        flex-direction: column;
        gap: 14px;
      }
      .de-modal.wide { width: min(620px, calc(100% - 32px)); }
      .de-modal-head {
        display: flex;
        align-items: center;
        justify-content: space-between;
      }
      .de-modal-head h3 {
        margin: 0;
        font: 600 16px/1.2 var(--font-display);
      }
      .de-keys-grid {
        display: grid;
        grid-template-columns: 1fr 1fr;
        gap: 14px 22px;
      }
      .de-keys-col h4 {
        margin: 0 0 8px;
        font: 600 10.5px/1 var(--font-ui);
        text-transform: uppercase;
        letter-spacing: 0.06em;
        color: var(--ink-muted);
      }
      .de-key-row {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 10px;
        padding: 5px 0;
        border-bottom: 1px solid var(--hairline);
        font-size: 12.5px;
        color: var(--ink-secondary);
      }
      .de-key-row:last-child { border-bottom: 0; }
      .de-key-chips { display: inline-flex; gap: 4px; flex: none; }
    `;
    document.head.appendChild(style);
  }

  function mountHost() {
    ensureStyles();
    const frame = document.getElementById('appFrame') || document.body;
    let host = document.getElementById('deModalHost');
    if (!host) {
      host = document.createElement('div');
      host.id = 'deModalHost';
      frame.appendChild(host);
    }
    return host;
  }

  function closeAll() {
    const host = document.getElementById('deModalHost');
    if (host) host.innerHTML = '';
  }

  function openBookmark(ctx, onSaved) {
    const host = mountHost();
    const round = ctx.round || 3;
    const tick = ctx.tick || 17080;
    const player = ctx.player || 'nafany';
    const map = ctx.map || 'dust2';
    const mapName = ctx.mapName || 'Dust II';
    const logo = window.DEADEYE_LOGOS ? window.DEADEYE_LOGOS.mapLogo(map, 24) : '';

    host.innerHTML = `
      <div class="de-modal-bg" id="bmBg">
        <div class="de-modal" role="dialog" aria-modal="true" aria-label="Bookmark moment">
          <div class="de-modal-head">
            <h3>Bookmark moment</h3>
            <button class="btn-icon" id="bmClose" aria-label="Close">
              <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7"><path d="M4 4l8 8M12 4l-8 8" stroke-linecap="round"/></svg>
            </button>
          </div>
          <div style="display:flex;align-items:center;gap:9px;padding:8px 10px;border-radius:8px;background:var(--bg-recessed);border:1px solid var(--hairline);font-size:12.5px;">
            ${logo}
            <strong style="color:var(--ink-primary)">${mapName}</strong>
            <span style="color:var(--ink-muted)">·</span>
            <span class="mono" style="color:var(--ink-primary)">Round ${round}</span>
            <span style="color:var(--ink-muted)">·</span>
            <span class="mono" style="color:var(--ink-secondary)">Tick ${tick}</span>
            <span style="color:var(--ink-muted)">·</span>
            <span style="color:var(--ct);font-weight:500;">${player}</span>
          </div>
          <div style="display:flex;flex-direction:column;gap:6px;">
            <label for="bmInput" style="font-size:12px;color:var(--ink-secondary);font-weight:500;">Note</label>
            <input class="input" id="bmInput" type="text" placeholder="e.g. Smoke timing gap before B Doors swing" autofocus>
            <span style="font-size:11.5px;color:var(--ink-muted)">Saved locally in Bookmarks and survives cache rebuilds.</span>
          </div>
          <div style="display:flex;justify-content:flex-end;gap:8px;padding-top:4px;border-top:1px solid var(--hairline);">
            <button class="btn btn-sm btn-ghost" id="bmCancel">Cancel</button>
            <button class="btn btn-sm btn-primary" id="bmSave">Save bookmark</button>
          </div>
        </div>
      </div>
    `;

    const input = document.getElementById('bmInput');
    setTimeout(() => input && input.focus(), 20);

    function commit() {
      const note = (input.value || '').trim() || `Round ${round} on ${mapName} (${player})`;
      addBookmark({
        map, mapName, left: 'The One', right: 'MOUZ', sl: 13, sr: 11, date: 'Dec 11, 2026',
        round, tick, player, text: note
      });
      closeAll();
      if (onSaved) onSaved(note);
    }

    document.getElementById('bmClose').addEventListener('click', closeAll);
    document.getElementById('bmCancel').addEventListener('click', closeAll);
    document.getElementById('bmSave').addEventListener('click', commit);
    document.getElementById('bmBg').addEventListener('click', e => { if (e.target.id === 'bmBg') closeAll(); });
    input.addEventListener('keydown', e => {
      if (e.key === 'Enter') { e.preventDefault(); commit(); }
      if (e.key === 'Escape') { e.preventDefault(); closeAll(); }
    });
  }

  function openShortcuts() {
    const host = mountHost();
    host.innerHTML = `
      <div class="de-modal-bg" id="scBg">
        <div class="de-modal wide" role="dialog" aria-modal="true" aria-label="Keyboard shortcuts">
          <div class="de-modal-head">
            <h3>Keyboard shortcuts</h3>
            <button class="btn-icon" id="scClose" aria-label="Close">
              <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7"><path d="M4 4l8 8M12 4l-8 8" stroke-linecap="round"/></svg>
            </button>
          </div>
          <div class="de-keys-grid">
            <div class="de-keys-col">
              <h4>Playback</h4>
              <div class="de-key-row"><span>Play / Pause</span><span class="de-key-chips"><span class="kbd">Space</span></span></div>
              <div class="de-key-row"><span>Seek ±5 seconds</span><span class="de-key-chips"><span class="kbd">←</span><span class="kbd">→</span></span></div>
              <div class="de-key-row"><span>Step recorded sample</span><span class="de-key-chips"><span class="kbd">,</span><span class="kbd">.</span></span></div>
              <div class="de-key-row"><span>Lead-in / Exact event</span><span class="de-key-chips"><span class="kbd">R</span><span class="kbd">G</span></span></div>
              <div class="de-key-row"><span>Previous / Next round</span><span class="de-key-chips"><span class="kbd">↑</span><span class="kbd">↓</span></span></div>
            </div>
            <div class="de-keys-col">
              <h4>Cameras &amp; Studio</h4>
              <div class="de-key-row"><span>Switch 2D / 3D at tick</span><span class="de-key-chips"><span class="kbd">V</span></span></div>
              <div class="de-key-row"><span>Toggle Cinema HUD</span><span class="de-key-chips"><span class="kbd">Tab</span></span></div>
              <div class="de-key-row"><span>3D X-ray / Mute audio</span><span class="de-key-chips"><span class="kbd">X</span><span class="kbd">M</span></span></div>
              <div class="de-key-row"><span>Focus player 1–10</span><span class="de-key-chips"><span class="kbd">1–9</span><span class="kbd">0</span></span></div>
              <div class="de-key-row"><span>Analysis drawer / Floor</span><span class="de-key-chips"><span class="kbd">A</span><span class="kbd">L</span></span></div>
              <div class="de-key-row"><span>Import / Search / Settings</span><span class="de-key-chips"><span class="kbd">⌘O</span><span class="kbd">⌘F</span><span class="kbd">⌘,</span></span></div>
            </div>
          </div>
          <div style="display:flex;justify-content:space-between;align-items:center;padding-top:6px;border-top:1px solid var(--hairline);font-size:11.5px;color:var(--ink-muted);">
            <span>Free camera: WASD to move, Q / E for elevation, drag to look.</span>
            <button class="btn btn-sm" id="scDone">Done</button>
          </div>
        </div>
      </div>
    `;
    document.getElementById('scClose').addEventListener('click', closeAll);
    document.getElementById('scDone').addEventListener('click', closeAll);
    document.getElementById('scBg').addEventListener('click', e => { if (e.target.id === 'scBg') closeAll(); });
  }

  document.addEventListener('keydown', e => {
    if (e.key === 'Escape') closeAll();
    if ((e.metaKey || e.ctrlKey) && e.key === '/') {
      e.preventDefault();
      openShortcuts();
    }
  });

  return { loadBookmarks, saveBookmarks, addBookmark, openBookmark, openShortcuts, closeAll };
})();
