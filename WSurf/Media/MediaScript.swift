// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation

/// The script every frame runs: it reports what plays, drives the transport,
/// and answers a Picture in Picture request with a gesture the app can supply.
enum MediaScript {
    nonisolated static let source = """
    (function () {
      if (window.__wsurfMedia) { return; }
      // Chromium's PDF viewer plays nothing and must not be spoken to: it takes whoever messages its window for the page embedding
      // it and answers them, and the browser ends a renderer that messages the frame a PDF is drawn in. So neither the viewer nor
      // that frame, its child, runs this script (`wsurf-mute?`).
      const pdfViewer = 'chrome-extension://mhjfbmdgcfjbbpaeojofohoefgiehjai';
      if (location.origin === pdfViewer || location.ancestorOrigins?.[0] === pdfViewer) { return; }
      window.__wsurfMedia = true;
      const post = function (message) {
        try { globalThis.__wsurfSend?.('wsurfpip', message); } catch (e) {}
      };
      let video = null;
      let gestureAttempts = 0;
      let muteAll = false;
      // Each document names itself, so the app can tell the frames of one page apart and count the page as playing while any
      // of them does: a player in an iframe, of another site too. The same script reports the same way wherever it runs.
      const isTop = window === window.top;
      const frameKey = Math.random().toString(36).slice(2, 12) + Date.now().toString(36);
      let scanTimer = null;
      let pendingScan = null;
      let pendingShadowScan = false;
      let pageHidden = false;
      const shadowRoots = new Set();
      let lastFullShadowScanAt = 0;
      const fullShadowScanInterval = 2000;
      function media() {
        const list = Array.prototype.slice.call(document.querySelectorAll('video, audio'));
        if (shadowRoots.size) {
          shadowRoots.forEach(function (root) {
            if (!root.host || !root.host.isConnected) {
              shadowRoots.delete(root);
              return;
            }
            Array.prototype.forEach.call(root.querySelectorAll('video, audio'), function (m) {
              list.push(m);
            });
          });
        }
        return list;
      }
      function primary() {
        if (video && !video.isConnected) { video = null; }
        return video || media()[0] || null;
      }
      // What the app silences it marks, so a tab it muted still counts as playing, and unmuting gives back only what it took:
      // a video the page muted itself (a quiet background loop) stays muted.
      function silence(m) {
        if (!m.muted) { m.__wsurfMuted = true; m.muted = true; }
      }
      function restore(m) {
        if (m.__wsurfMuted) { m.__wsurfMuted = false; m.muted = false; }
      }
      // The state lives in each frame, and a new document starts without it, so a frame passes it down to its frames and
      // a new frame asks its parent (`wsurf-mute?`).
      function setMuteAll(on) {
        muteAll = on;
        media().forEach(on ? silence : restore);
        Array.prototype.forEach.call(document.querySelectorAll('iframe'), function (f) {
          try { f.contentWindow.postMessage('wsurf-mute:' + (on ? 1 : 0), '*'); } catch (e) {}
        });
      }
      // The person's own input in this frame: a page script cannot fake it (`isTrusted`). It tells a frame the person pointed at from
      // one that merely holds a player they did not touch, an advertisement for one.
      let lastInputAt = -1e9;
      ['pointerdown', 'mousedown', 'keydown', 'touchstart'].forEach(function (name) {
        document.addEventListener(name, function (event) {
          if (event.isTrusted) { lastInputAt = performance.now(); }
        }, { capture: true, passive: true });
      });
      function audible(m) {
        if (m.paused || m.ended) { return false; }
        if (m.muted ? m.__wsurfMuted !== true : m.volume <= 0) { return false; }
        var tracks = m.audioTracks;
        if (tracks && m.readyState >= 2 && tracks.length === 0) { return false; }
        return true;
      }
      function anyPlaying() {
        return media().some(audible);
      }
      // The page's own document says `audio:`, a frame `frameaudio:<key>:`. A frame starts out quiet: no word for a frame
      // that has nothing to play, which most of them have not.
      let lastAudio = isTop ? null : false;
      function audioMessage(playing) {
        return (isTop ? 'audio:' : 'frameaudio:' + frameKey + ':') + (playing ? 1 : 0);
      }
      function reportAudio() {
        // A frame that is going (`pagehide`) has said its sound is over; its player's last events say nothing new.
        if (pageHidden && !isTop) { return; }
        const playing = anyPlaying();
        if (playing === lastAudio) { return; }
        lastAudio = playing;
        post(audioMessage(playing));
      }
      let lastVideo = null;
      function reportVideo() {
        const has = media().some(function (m) { return m.videoWidth > 0; });
        if (has === lastVideo) { return; }
        lastVideo = has;
        post('video:' + (has ? 1 : 0));
      }
      let lastMeta = '';
      function posterImage() {
        if (window !== window.top) { return ''; }
        var m = primary();
        var found = (m && m.poster) || '';
        if (!found) {
          var sources = ['meta[property="og:image"]', 'meta[name="twitter:image"]', 'link[rel="image_src"]'];
          for (var i = 0; i < sources.length && !found; i += 1) {
            var node = document.querySelector(sources[i]);
            if (node) { found = node.content || node.href || ''; }
          }
        }
        if (!found) { return ''; }
        try { return new URL(found, location.href).href; } catch (e) { return ''; }
      }
      function sendMeta() {
        try {
          var m = navigator.mediaSession ? navigator.mediaSession.metadata : null;
          var art = '';
          if (m && m.artwork && m.artwork.length) {
            art = m.artwork[m.artwork.length - 1].src || '';
          }
          var guessed = !art;
          if (guessed) { art = posterImage(); }
          if (!m && !art) { return; }
          var payload = JSON.stringify({
            t: (m && m.title) || '',
            a: (m && m.artist) || '',
            al: (m && m.album) || '',
            art: art,
            g: guessed ? '1' : '0'
          });
          if (payload === lastMeta) { return; }
          lastMeta = payload;
          post('meta:' + payload);
        } catch (e) {}
      }
      function stageElement() {
        const media = primary();
        if (media) { return media; }
        let best = null;
        let bestArea = 40000;
        Array.prototype.forEach.call(document.querySelectorAll('iframe'), function (frame) {
          const box = frame.getBoundingClientRect();
          const area = box.width * box.height;
          if (area > bestArea) { bestArea = area; best = frame; }
        });
        return best;
      }
      let lastRect = '';
      function reportRect() {
        if (window !== window.top) { return; }
        const stage = stageElement();
        let payload = '';
        if (stage) {
          const box = stage.getBoundingClientRect();
          if (box.width > 0 && box.height > 0) {
            payload = JSON.stringify({
              x: Math.round(box.left),
              y: Math.round(box.top),
              w: Math.round(box.width),
              h: Math.round(box.height)
            });
          }
        }
        if (payload === lastRect) { return; }
        lastRect = payload;
        post('rect:' + payload);
      }
      function forgetReportedRect() { lastRect = ''; }
      function revealStage() {
        forgetReportedRect();
        if (window !== window.top) { return; }
        const stage = stageElement();
        if (!stage) { return; }
        const box = stage.getBoundingClientRect();
        const outside = box.top < 0 || box.left < 0 ||
          box.bottom > window.innerHeight || box.right > window.innerWidth;
        if (outside) {
          try { stage.scrollIntoView({ block: 'nearest', inline: 'nearest' }); } catch (e) {}
        }
        reportRect();
      }
      const MAX_REAL_DURATION = 1e7;
      function realDuration(m) {
        const raw = m.duration;
        return (isFinite(raw) && raw > 0 && raw < MAX_REAL_DURATION) ? raw : 0;
      }
      let durationRises = 0;
      let lastDuration = -1;
      function forgetDuration() { durationRises = 0; lastDuration = -1; }
      function stretches(m) {
        const now = m.duration;
        if (lastDuration >= 0) {
          if (now > lastDuration + 0.2) {
            durationRises = Math.min(durationRises + 1, 3);
          } else if (Math.abs(now - lastDuration) <= 0.2) {
            durationRises = Math.max(durationRises - 1, 0);
          } else {
            durationRises = 0;
          }
        }
        lastDuration = now;
        return durationRises >= 2;
      }
      function isLive(m) {
        const raw = m.duration;
        if (isNaN(raw) || raw === 0) { return false; }
        if (realDuration(m) === 0) { return true; }
        return stretches(m);
      }
      function sendState() {
        const video = primary();
        if (!video) { return; }
        if (!video.paused && !video.ended) { lastPlayedAt = performance.now(); }
        post('state:' + JSON.stringify({
          t: video.currentTime || 0,
          d: realDuration(video),
          l: isLive(video) ? 1 : 0,
          p: video.paused ? 0 : 1,
          v: video.volume,
          m: video.muted ? 1 : 0,
          w: video.videoWidth || 0
        }));
      }
      function clamp(value, low, high) { return Math.max(low, Math.min(high, value)); }
      function command(data) {
        const arg = parseFloat(data.slice(data.indexOf(':') + 1));
        if (data === 'wsurf-reveal') {
          revealStage();
          return;
        }
        if (data === 'wsurf-rect') {
          forgetReportedRect();
          reportRect();
          return;
        }
        if (data === 'wsurf-resend') {
          lastMeta = '';
          lastAudio = null;
          lastVideo = null;
          if (refreshShadowRoots(true)) { bindMedia(); }
          sendMeta();
          sendState();
          reportAudio();
          reportVideo();
          updatePolling();
          Array.prototype.forEach.call(document.querySelectorAll('iframe'), function (f) {
            try { f.contentWindow.postMessage('wsurf-resend', '*'); } catch (e) {}
          });
          return;
        }
        // Before the player is looked for: a page with nothing to play yet still has to start muted when it has some.
        if (data.indexOf('wsurf-mute:') === 0) {
          if (refreshShadowRoots(true)) { bindMedia(); }
          setMuteAll(arg === 1);
          if (primary()) { sendState(); }
          return;
        }
        const video = primary();
        if (!video) { return; }
        const duration = realDuration(video);
        if (data === 'wsurf-play') { const p = video.play(); if (p) { p.catch(function () {}); } }
        else if (data === 'wsurf-pause') { video.pause(); }
        else if (data.indexOf('wsurf-seek:') === 0) {
          video.currentTime = clamp(video.currentTime + arg, 0, duration || video.currentTime + arg);
        } else if (data.indexOf('wsurf-seekto:') === 0) {
          if (duration) { video.currentTime = clamp(duration * arg, 0, duration); }
        } else if (data.indexOf('wsurf-seekabs:') === 0) {
          video.currentTime = clamp(arg, 0, duration || arg);
        } else if (data.indexOf('wsurf-volume:') === 0) {
          video.muted = arg <= 0;
          video.volume = clamp(arg, 0, 1);
        }
        sendState();
      }
      let armedGesture = null;
      let armedGestureExpiry = null;
      let armedAt = 0;
      let lastPlayedAt = 0;
      function playedRecently() {
        return lastPlayedAt > 0 && performance.now() - lastPlayedAt < 4000;
      }
      function gesturePoint() {
        if (window !== window.top) { return null; }
        const box = video.getBoundingClientRect();
        const candidates = [
          [box.left + box.width / 2, box.top + box.height / 2],
          [box.left + 10, box.top + 10],
          [box.left + box.width / 2, Math.max(box.top - 12, 6)],
          [10, 10],
          [window.innerWidth / 2, 8]
        ];
        for (const pair of candidates) {
          const x = pair[0];
          const y = pair[1];
          if (x < 1 || y < 1 || x >= window.innerWidth - 1 || y >= window.innerHeight - 1) { continue; }
          const found = document.elementFromPoint(x, y);
          if (found && found.tagName !== 'IFRAME' && found.tagName !== 'EMBED' && found.tagName !== 'OBJECT') {
            return { x: Math.round(x), y: Math.round(y) };
          }
        }
        return null;
      }
      const swallowed = ['pointerdown', 'pointerup', 'mousedown', 'mouseup'];
      function isOurGesture() {
        return performance.now() - armedAt < 2000;
      }
      function swallow(event) {
        if (isOurGesture()) { event.stopPropagation(); }
      }
      function disarmGesture() {
        if (armedGesture) {
          document.removeEventListener('click', armedGesture, true);
          swallowed.forEach(function (name) {
            document.removeEventListener(name, swallow, true);
          });
          armedGesture = null;
        }
        if (armedGestureExpiry) {
          clearTimeout(armedGestureExpiry);
          armedGestureExpiry = null;
        }
      }
      function armGesture(onlyWhilePlaying) {
        if (!video || video.webkitPresentationMode === 'picture-in-picture') { return; }
        if (onlyWhilePlaying && (video.ended || (video.paused && !playedRecently()))) {
          post('diag:not-playing');
          return;
        }
        if (!video.videoWidth || typeof video.webkitSetPresentationMode !== 'function') {
          post('diag:no-video');
          return;
        }
        if (gestureAttempts >= 4) { post('diag:gave-up'); gestureAttempts = 0; return; }
        gestureAttempts += 1;
        disarmGesture();
        armedAt = performance.now();
        armedGesture = function (event) {
          const ours = isOurGesture();
          disarmGesture();
          if (ours && event) {
            event.stopPropagation();
            event.preventDefault();
          }
          const wasPlaying = !video.paused || playedRecently();
          try {
            allowPiP(video);
            video.webkitSetPresentationMode('picture-in-picture');
          } catch (err) {
            post('diag:error ' + err.message);
          }
          setTimeout(function () {
            if (wasPlaying && video && video.paused) {
              const p = video.play();
              if (p) { p.catch(function () {}); }
            }
            if (video && video.webkitPresentationMode !== 'picture-in-picture') {
              armGesture(onlyWhilePlaying);
            }
            else { gestureAttempts = 0; }
          }, 700);
        };
        document.addEventListener('click', armedGesture, true);
        swallowed.forEach(function (name) {
          document.addEventListener(name, swallow, true);
        });
        armedGestureExpiry = setTimeout(function () {
          disarmGesture();
          gestureAttempts = 0;
          post('diag:gesture-expired');
        }, 10000);
        const target = gesturePoint();
        if (target) { post('pipat:' + target.x + ',' + target.y); }
        post('diag:need-gesture');
      }
      window.addEventListener('message', function (event) {
        const data = event.data;
        if (typeof data !== 'string' || data.indexOf('wsurf-') !== 0) { return; }
        if (data === 'wsurf-mute?') {
          if (muteAll && event.source) { try { event.source.postMessage('wsurf-mute:1', '*'); } catch (e) {} }
          return;
        }
        if (event.source !== window && event.source !== window.parent) { return; }
        if (data === 'wsurf-pip' || data === 'wsurf-pip-auto') {
          gestureAttempts = 0;
          if (video && video.videoWidth) { revealStage(); }
          armGesture(data === 'wsurf-pip-auto');
          return;
        }
        if (data === 'wsurf-pip-exit') {
          disarmGesture();
          gestureAttempts = 0;
          if (video) { try { video.webkitSetPresentationMode('inline'); } catch (e) {} }
          return;
        }
        command(data);
      });
      function bind(found, asPrimary) {
        if (!found) { return; }
        if (asPrimary) { video = found; }
        if (!found.__wsurfBound) {
          found.__wsurfBound = true;
          if (muteAll) { silence(found); }
          ['play', 'pause', 'timeupdate', 'volumechange', 'durationchange', 'seeked', 'ended', 'loadedmetadata', 'emptied', 'resize']
            .forEach(function (name) { found.addEventListener(name, mediaChanged); });
          ['play', 'pause', 'ended', 'emptied', 'volumechange']
            .forEach(function (name) { found.addEventListener(name, reportAudio); });
          found.addEventListener('volumechange', function () {
            if (!muteAll || found.muted) { return; }
            // Only the person lifts a mute, by pressing the player's own control: the frame has just had user activation (a click,
            // a key), and a frame that is not the page's has had the input itself. A page script that sets `muted = false` on
            // its own (an advertisement does) has neither: the player is silenced again at once, and the mute stays.
            const acted = navigator.userActivation?.isActive === true;
            if (acted && (isTop || performance.now() - lastInputAt < 5000)) {
              muteAll = false;
              post(isTop ? 'tabunmuted' : 'tabunmuted:direct');
            } else {
              silence(found);
            }
          });
          found.addEventListener('ended', function () { post('ended'); });
          found.addEventListener('webkitpresentationmodechanged', function () {
            post(found.webkitPresentationMode);
          });
        }
        sendState();
        reportAudio();
      }
      function mediaChanged(event) {
        sendState();
        if (!pageHidden && !document.hidden) { sendMeta(); }
        if (['loadedmetadata', 'emptied', 'resize'].includes(event.type)) { reportVideo(); }
        if (['play', 'pause', 'ended', 'emptied'].includes(event.type)) { updatePolling(); }
      }
      function allowPiP(v) {
        if (v.disablePictureInPicture) { v.disablePictureInPicture = false; }
        if (v.hasAttribute('disablepictureinpicture')) {
          v.removeAttribute('disablepictureinpicture');
        }
      }
      function mainVideo(visible) {
        let best = null;
        let bestScore = 0;
        media().forEach(function (v) {
          if (v.tagName !== 'VIDEO') { return; }
          let score = 1;
          if (visible) {
            const box = v.getBoundingClientRect();
            score = Math.max(box.width * box.height, 1);
          }
          if (!v.paused && !v.ended) { score *= 4; }
          if (score > bestScore) { bestScore = score; best = v; }
        });
        return best;
      }
      // A frame that is removed, or shows another page, may not get to say its sound is over, so a document that sees one of its
      // frames go says so, and the app asks the frames that remain again (`wsurf-resend`).
      let frameCount = 0;
      function checkFrames() {
        const found = document.querySelectorAll('iframe').length;
        if (found < frameCount) { post('frames:moved'); }
        frameCount = found;
      }
      const mutationOptions = {
        childList: true, subtree: true, characterData: true, attributes: true,
        attributeFilter: ['src', 'poster', 'content', 'href', 'rel', 'style', 'class', 'disablepictureinpicture']
      };
      function handlePlayCapture(event) {
        const target = event.target;
        if (!target || (target.tagName !== 'VIDEO' && target.tagName !== 'AUDIO')) { return; }
        if (muteAll && target.muted === false) { silence(target); }
        if (!target.__wsurfBound) { bind(target, false); }
        reportAudio();
      }
      function observeShadowRoot(root) {
        if (!root || shadowRoots.has(root)) { return; }
        shadowRoots.add(root);
        try {
          changes.observe(root, mutationOptions);
          root.addEventListener('play', handlePlayCapture, true);
        } catch (e) {}
      }
      function discoverShadowRoots(node) {
        if (!node || node.nodeType !== 1) { return false; }
        let found = false;
        if (node.shadowRoot && !shadowRoots.has(node.shadowRoot)) {
          observeShadowRoot(node.shadowRoot);
          found = true;
        }
        if (node.shadowRoot) {
          const shadowChildren = node.shadowRoot.children;
          for (let i = 0; i < shadowChildren.length; i += 1) {
            if (discoverShadowRoots(shadowChildren[i])) { found = true; }
          }
        }
        const children = node.children;
        for (let i = 0; i < children.length; i += 1) {
          if (discoverShadowRoots(children[i])) { found = true; }
        }
        return found;
      }
      function refreshShadowRoots(force) {
        const now = Date.now();
        if (!force && now - lastFullShadowScanAt < fullShadowScanInterval) { return false; }
        lastFullShadowScanAt = now;
        return discoverShadowRoots(document.documentElement);
      }
      function bindMedia() {
        media().forEach(function (m) {
          if (m.tagName === 'VIDEO') { allowPiP(m); }
          if (!m.__wsurfBound) { bind(m, false); }
        });
      }
      function scan(shadowScan) {
        if (pageHidden) { return; }
        checkFrames();
        if (shadowScan === 'force') { refreshShadowRoots(true); }
        else if (shadowScan === true) { refreshShadowRoots(false); }
        const visible = !document.hidden;
        const main = mainVideo(visible);
        if (main && main !== video) {
          forgetDuration();
          bind(main, true);
        }
        bindMedia();
        if (visible) { sendMeta(); reportRect(); }
        reportAudio();
        reportVideo();
        updatePolling();
      }
      // Poll only visible playback; mutations and geometry events cover idle pages.
      function updatePolling() {
        const needsPolling = !pageHidden && !document.hidden && media().some(function (m) {
          return !m.paused && !m.ended;
        });
        if (needsPolling && scanTimer === null) { scanTimer = setInterval(function () { scan(); }, 500); }
        else if (!needsPolling && scanTimer !== null) {
          clearInterval(scanTimer);
          scanTimer = null;
        }
      }
      function scheduleScan(includeHidden, shadowScan) {
        if (shadowScan === 'force') { pendingShadowScan = 'force'; }
        else if (shadowScan === true && pendingShadowScan !== 'force') { pendingShadowScan = true; }
        if (pageHidden || (document.hidden && includeHidden !== true) || pendingScan !== null) { return; }
        pendingScan = setTimeout(function () {
          const requestedShadowScan = pendingShadowScan;
          pendingScan = null;
          pendingShadowScan = false;
          scan(requestedShadowScan);
        }, 80);
      }
      const relevant = 'video,audio,iframe,meta,link,title';
      function containsTrackedShadowRoot(node) {
        if (!shadowRoots.size || !node || node.nodeType !== 1) { return false; }
        for (const root of shadowRoots) {
          const host = root.host;
          if (!host) { continue; }
          if (host === node || !host.isConnected || (typeof node.contains === 'function' && node.contains(host))) {
            return true;
          }
        }
        return false;
      }
      function containsRelevant(node, selector, discoverShadows) {
        if (node.nodeType !== 1) { return false; }
        if (!discoverShadows && containsTrackedShadowRoot(node)) { return true; }
        const matchesSelector = node.matches(selector) || node.querySelector(selector) !== null;
        if (!discoverShadows || (!node.shadowRoot && node.childElementCount === 0)) {
          return matchesSelector;
        }
        return discoverShadowRoots(node) || matchesSelector;
      }
      const changes = new MutationObserver(function (records) {
        const selector = document.hidden ? 'video,audio,iframe' : relevant;
        const needsScan = records.some(function (record) {
          if (record.type === 'attributes') { return record.target.matches(selector); }
          if (record.target.nodeType === 1 && record.target.matches('title')) { return !document.hidden; }
          if (record.type === 'characterData') { return !document.hidden && record.target.parentElement?.matches('title'); }
          if (record.type === 'childList' && !document.hidden && video && video.isConnected) { return true; }
          return Array.from(record.addedNodes).some(node => containsRelevant(node, selector, true)) ||
            Array.from(record.removedNodes).some(node => containsRelevant(node, selector, false));
        });
        if (needsScan) { scheduleScan(true); }
      });
      function observeChanges() {
        changes.observe(document.documentElement || document, mutationOptions);
        shadowRoots.forEach(function (root) {
          if (root.host && root.host.isConnected) {
            changes.observe(root, mutationOptions);
          } else {
            shadowRoots.delete(root);
          }
        });
      }
      addEventListener('load', function () { scheduleScan(false, true); }, { once: true });
      document.addEventListener('scroll', function () { scheduleScan(); }, { capture: true, passive: true });
      window.addEventListener('resize', function () { scheduleScan(); });
      document.addEventListener('load', function (event) {
        if (event.target && event.target.tagName === 'IFRAME') { post('frames:moved'); }
      }, true);
      document.addEventListener('visibilitychange', function () {
        updatePolling();
        if (!document.hidden) { scheduleScan(); }
        else {
          if (pendingScan !== null) { clearTimeout(pendingScan); pendingScan = null; pendingShadowScan = false; }
          scan();
        }
      });
      window.addEventListener('pagehide', function () {
        pageHidden = true;
        // A frame that goes (removed, or showing another page) says its sound is over; the page may carry on without it.
        if (!isTop && lastAudio === true) { lastAudio = false; post(audioMessage(false)); }
        changes.disconnect();
        updatePolling();
        if (pendingScan !== null) { clearTimeout(pendingScan); pendingScan = null; pendingShadowScan = false; }
      });
      window.addEventListener('pageshow', function () {
        if (!pageHidden) { return; }
        pageHidden = false;
        observeChanges();
        scheduleScan(false, true);
      });
      // A player the page starts while the app has it muted is silenced before the first sound, not at the next scan.
      document.addEventListener('play', handlePlayCapture, true);
      if (isTop) { post('hello'); }
      else { try { window.parent.postMessage('wsurf-mute?', '*'); } catch (e) {} }
      scan('force');
      observeChanges();
    })();
    """
}
