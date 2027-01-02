/**
  * Waveform: the track's waveform in place of the progress bar on the Material Skin "Now Playing" page
  * (as in Roon). Loaded by the custom.js block the Waveform plugin sets up.
 *
  * Material's bar (#pos-slider, component lms-progressbar) stays in place and works as before (clicking and
  * dragging seek: Material works out the position from clientX and the bar width); it only gets taller, its
  * color is hidden, and a canvas with the waveform is drawn over it. The waveform is asked from LMS
  * (["waveform","get","url:..."]) for local files and streams with a recorded waveform (VUMeter plugin);
  * until it is there, the bar is the same as before.
  * The thin bar at the bottom of the screen (.np-bar) is not touched. The track's dynamic range (when
  * measured) is added to the end of the format line (.np-tech, and .np-bar-tech in the bottom bar): "DR12",
  * with the album DR and the peak in dBFS in its tooltip.
  * Everything is in one function.
 */
(function () {
    'use strict';

    var WAIT_MS = 200;
    var WAIT_LIMIT = 300;
    var TICK_MS = 250;
    var RETRY_FAST = 1000;     // the waveform is still being computed: the first 15 times every second (FLAC is done in 1-3 s)
    var RETRY_MS = 3000;       // ... then every 3 s (hi-res, DSD)
    var RETRY_LIMIT = 75;      // ... about 3.5 minutes in all
    var CACHE = 20;            // waveforms kept in memory
    var NEXT_AGAIN = 15;       // s before the end of the track: look again which track is next
    var BAR_PX = 5;            // step between bars (bar 3 px, gap 2 px)

    var waves = {};            // url -> { state: loading|wait|ok|none, rms, max, tries, retry }
    var order = [];
    var np = null;
    var nextKey = "";          // the queue state the next track was last asked for

    function globalType(name) {
        try {
            return (0, eval)("typeof " + name);
        } catch (e) {
            return "undefined";
        }
    }

    function missingGlobals() {
        return ["app", "lmsCommand"].filter(function (name) { return "undefined" == globalType(name); });
    }

    function findNp(vm) {
        if (vm.$options && "lms-now-playing" == vm.$options.name) {
            return vm;
        }
        var kids = vm.$children || [];
        for (var i = 0; i < kids.length; ++i) {
            var found = findNp(kids[i]);
            if (found) {
                return found;
            }
        }
        return undefined;
    }

    function remember(url, w) {
        waves[url] = w;
        order = order.filter(function (u) { return u != url; });
        order.push(url);
        while (order.length > CACHE) {
            delete waves[order.shift()];
        }
    }

    // the waveform is there, but its DR is not measured yet (waveform from an earlier version, being computed
    // again): ask again, and the waveform stays on screen
    function refreshDr(url, w) {
        if (w.drBusy || w.drTries >= 40 || Date.now() < (w.drRetry || 0)) {
            return;
        }
        w.drBusy = true;
        w.drTries = (w.drTries || 0) + 1;
        lmsCommand("", ["waveform", "get", "url:" + url]).then(function (resp) {
            var res = (resp && resp.data && resp.data.result) || {};
            if (undefined !== res.dr) {
                w.dr = +res.dr;
                w.albumDr = undefined === res.album_dr ? null : +res.album_dr;
                w.drPeak = undefined === res.dr_peak ? null : +res.dr_peak;
            }
        }).catch(function () {}).then(function () {
            w.drBusy = false;
            w.drRetry = Date.now() + (w.drTries < 15 ? RETRY_FAST * 2 : RETRY_MS * 2);
        });
    }

    function load(url) {
        var w = waves[url];
        if (w && "ok" == w.state && null === w.dr && url.indexOf("file:") == 0) {
            refreshDr(url, w);
        }
        if (w && ("ok" == w.state || "none" == w.state || "loading" == w.state || ("wait" == w.state && Date.now() < w.retry))) {
            return w;
        }
        var tries = w ? w.tries + 1 : 1;
        w = { state: "loading", tries: tries };
        remember(url, w);
        lmsCommand("", ["waveform", "get", "url:" + url]).then(function (resp) {
            var res = (resp && resp.data && resp.data.result) || {};
            if (Array.isArray(res.rms) && res.rms.length) {
                w.rms = res.rms.map(Number);
                w.max = Math.max.apply(null, w.rms) || 1;
                w.dr = undefined === res.dr ? null : +res.dr;
                w.albumDr = undefined === res.album_dr ? null : +res.album_dr;
                w.drPeak = undefined === res.dr_peak ? null : +res.dr_peak;
                w.state = "ok";
            } else if ("not_ready" == res.error && tries < RETRY_LIMIT) {
                w.state = "wait";
                w.retry = Date.now() + (tries < 15 ? RETRY_FAST : RETRY_MS);
            } else {
                w.state = "none";
            }
        }).catch(function () {
            w.state = "wait";
            w.retry = Date.now() + 4 * RETRY_MS;
        });
        return w;
    }

    // The next track's waveform is fetched while the current track plays, so the wave does not disappear when the
    // track changes. Asked once per track and queue state, and again shortly before the end, in case the queue
    // was reordered. Only one request for the waveform itself: if it is still being computed, load() goes on
    // asking when the track starts.
    function preloadNext(ps, cur) {
        var q = ps.playlist;
        var player = np.$store && np.$store.state.player;
        if (!q || !player || !(q.count > 1) || !(q.current >= 0) || 1 == q.repeat) {
            return;
        }
        var next = q.current + 1;
        if (next >= q.count) {
            if (2 != q.repeat) {
                return;
            }
            next = 0;
        }
        var ending = cur.duration > 0 && (100 - (+cur.pospc || 0)) * cur.duration / 100 < NEXT_AGAIN;
        var key = [player.id, cur.url, q.current, q.count, q.shuffle, q.repeat, ending].join("|");
        if (key == nextKey) {
            return;
        }
        nextKey = key;
        lmsCommand(player.id, ["status", next, 1, "tags:u"]).then(function (resp) {
            var res = (resp && resp.data && resp.data.result) || {};
            var url = res.playlist_loop && res.playlist_loop[0] && res.playlist_loop[0].url;
            if (url && !waves[url]) {
                load(url);
            }
        }).catch(function () {});
    }

    function addStyle() {
        var css = document.createElement("style");
        css.textContent =
            // wave 40 px: grows upwards (the format line goes up by the same amount, the 5 px gap to the wave
            // stays), the bottom edge and the buttons below stay where they were; the times left and right in the middle of the wave
            // --wf-lift (0..20 px, set in tick): how far the wave and the format line go up. On a short phone
            // screen there is less room under the track details (rating stars), then the wave is lower; the
            // space it takes in the layout stays 40 px, so nothing else moves
            ".pbar.wf-on, .msk-is-non-touch .pbar.wf-on:hover { height: calc(20px + var(--wf-lift, 20px)) !important; margin-top: 5px !important;" +
            " margin-bottom: calc(20px - var(--wf-lift, 20px)) !important;" +
            " transform: translateY(calc(-1 * var(--wf-lift, 20px))); background: transparent !important; border-radius: 0; }" +
            "body.wf-np .np-tech { transform: translateY(calc(-1 * var(--wf-lift, 20px))); }" +
            "body.wf-np .np-pos, body.wf-np .np-duration { transform: translateY(calc((20px - var(--wf-lift, 20px)) / 2 - 3px)); }" +
            ".pbar.wf-on .value, .pbar.wf-on .buffer { opacity: 0 !important; }" +
            ".pbar .wf-canvas { position: absolute; left: 0; top: 0; width: 100%; height: 100%; pointer-events: none; display: none; }" +
            ".pbar.wf-on .wf-canvas { display: block; }" +
            ".wf-dr { white-space: nowrap; }";
        document.head.appendChild(css);
    }

    // the played part has Material's color (theme), the rest the same color, more transparent
    function colors(bar) {
        var v = bar.querySelector(".value");
        var c = v ? getComputedStyle(v).backgroundColor : "";
        var m = /rgba?\(([\d.]+),\s*([\d.]+),\s*([\d.]+)/.exec(c || "");
        var rgb = m ? m[1] + "," + m[2] + "," + m[3] : "255,255,255";
        return { played: "rgb(" + rgb + ")", rest: "rgba(" + rgb + ",.4)", paused: "rgba(" + rgb + ",.3)" };
    }

    function draw(bar, w, pct, playing) {
        var c = bar.querySelector("canvas.wf-canvas");
        if (!c) {
            c = document.createElement("canvas");
            c.className = "wf-canvas";
            bar.appendChild(c);
        }
        var W = c.clientWidth, H = c.clientHeight;
        if (!W || !H) {
            return;
        }
        var dpr = window.devicePixelRatio || 1;
        var bars = Math.max(40, Math.floor(W / BAR_PX));
        var played = Math.round(bars * Math.min(100, Math.max(0, pct)) / 100);
        var col = colors(bar);
        var key = [w.max, w.rms.length, W, H, dpr, played, playing, col.played].join("|");
        if (key == c.wfKey) {
            return;
        }
        c.wfKey = key;
        if (c.width != Math.round(W * dpr)) {
            c.width = Math.round(W * dpr);
        }
        if (c.height != Math.round(H * dpr)) {
            c.height = Math.round(H * dpr);
        }
        var g = c.getContext("2d");
        g.setTransform(dpr, 0, 0, dpr, 0, 0);
        g.clearRect(0, 0, W, H);
        var n = w.rms.length, step = W / bars, bw = Math.max(1, Math.round(step * 0.6));
        for (var i = 0; i < bars; ++i) {
            var a = Math.floor(i * n / bars), b = Math.max(a + 1, Math.floor((i + 1) * n / bars)), v = 0;
            for (var j = a; j < b && j < n; ++j) {
                v = Math.max(v, w.rms[j]);
            }
            var h = Math.max(3, Math.round(H * Math.min(1, v / w.max)));
            var x = Math.round(i * step), y = Math.round((H - h) / 2);
            g.fillStyle = i < played ? col.played : playing ? col.rest : col.paused;
            if (g.roundRect) {
                g.beginPath();
                g.roundRect(x, y, bw, h, bw / 2);
                g.fill();
            } else {
                g.fillRect(x, y, bw, h);
            }
        }
    }

    // "DR12" at the end of the format line; Material only changes the text of that line, so the element is added
    // (and put back if Vue removes it) on every step
    function showDr(w) {
        var dr = w && "ok" == w.state && null !== w.dr && !isNaN(w.dr) ? Math.round(w.dr) : null;
        var techs = document.querySelectorAll(".np-tech, .np-bar-tech");
        for (var i = 0; i < techs.length; ++i) {
            var t = techs[i], el = t.querySelector(".wf-dr");
            if (null === dr || !t.textContent.trim().length) {
                if (el) {
                    el.remove();
                }
                continue;
            }
            if (!el) {
                el = document.createElement("span");
                el.className = "wf-dr";
                t.appendChild(el);
            }
            var text = " \u2022 DR" + dr;
            var tip = "Dynamic range DR" + dr + (null !== w.albumDr ? ", album DR" + w.albumDr : "") +
                (null !== w.drPeak ? ", peak " + w.drPeak.toFixed(1) + " dBFS" : "");
            if (el.textContent != text) {
                el.textContent = text;
            }
            if (el.title != tip) {
                el.title = tip;
            }
        }
    }

    // room between the track details (last line: rating stars or album) and the format line, portrait only
    var lift = 20;
    function setLift() {
        var l = 20;
        var tech = document.querySelector(".np-controls .np-tech");
        var info = document.querySelector(".np-portrait-track-info");
        var last = info && info.querySelector("#np-track-info") && info.querySelector("#np-track-info").lastElementChild;
        if (tech && last && info.getBoundingClientRect().height > 0) {    // (offsetParent is null in a fixed container)
            var bottom = Math.min(last.getBoundingClientRect().bottom, info.getBoundingClientRect().bottom);
            var room = tech.getBoundingClientRect().top + lift - bottom - 4;
            l = Math.max(0, Math.min(20, Math.floor(room)));
        }
        if (l != lift) {
            lift = l;
            document.body.style.setProperty("--wf-lift", l + "px");
        }
    }

    function tick() {
        try {
            if (!np || np._isDestroyed) {
                np = findNp(app);
            }
            var ps = np && np.playerStatus;
            var cur = ps && ps.current;
            var url = cur && cur.url;
            // local files, and streams whose waveform the VU meter service recorded (anything else: "none")
            var w = url ? load(url) : null;
            var on = !!(w && "ok" == w.state);
            if (w && "loading" != w.state) {
                preloadNext(ps, cur);
            }
            var bars = document.querySelectorAll(".pbar");
            var any = false;
            for (var i = 0; i < bars.length; ++i) {
                var bar = bars[i];
                var here = on && !bar.closest(".np-bar");
                any = any || here;
                if (bar.classList.contains("wf-on") != here) {
                    bar.classList.toggle("wf-on", here);
                }
                if (here) {
                    draw(bar, w, +cur.pospc || 0, !!ps.isplaying);
                }
            }
            showDr(w);
            if (document.body.classList.contains("wf-np") != any) {
                document.body.classList.toggle("wf-np", any);
            }
            if (any) {
                setLift();
            }
        } catch (e) {
            console.warn("Waveform:", e);
        }
    }

    function install() {
        if (window.waveformMaterialInstalled) {
            return;
        }
        window.waveformMaterialInstalled = true;
        addStyle();
        setInterval(tick, TICK_MS);
        tick();
    }

    function waitForMaterial(attempt) {
        var missing = missingGlobals();
        if (0 == missing.length) {
            install();
        } else if (attempt < WAIT_LIMIT) {
            setTimeout(function () { waitForMaterial(attempt + 1); }, WAIT_MS);
        } else {
            console.warn("Waveform: Material Skin changed, the waveform is disabled. Missing: " + missing.join(", "));
        }
    }

    waitForMaterial(0);
})();
