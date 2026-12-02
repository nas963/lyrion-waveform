/**
 * Waveform: talasni oblik pesme umesto trake napretka na Material Skin "Now Playing" strani
 * (kao kod Roon-a). Ucitava je custom.js koji postavlja plugin Waveform.
 *
 * Material-ova traka (#pos-slider, komponenta lms-progressbar) ostaje na mestu i radi kao i pre (klik i
 * prevlacenje premotavaju: Material racuna polozaj iz clientX i sirine trake); samo postaje visa, njena
 * boja se sakriva, a preko nje se crta canvas sa talasom. Talas se trazi od LMS-a
 * (["waveform","get","url:..."]) za lokalne fajlove i strimove sa snimljenim talasom (plugin VUMeter);
 * dok ga nema, traka je ista kao pre.
 * Tanka traka u donjem delu ekrana (.np-bar) se ne dira. Dinamicki opseg pesme (kad je izmeren) se
 * dodaje na kraj reda sa formatom fajla (.np-tech, i u donjoj traci .np-bar-tech): "DR12", u opisu i DR
 * albuma i vrh u dBFS.
 * Sve je u jednoj funkciji.
 */
(function () {
    'use strict';

    var WAIT_MS = 200;
    var WAIT_LIMIT = 300;
    var TICK_MS = 250;
    var RETRY_FAST = 1000;     // talas se jos racuna: prvih 15 puta svake sekunde (FLAC je gotov za 1-3 s)
    var RETRY_MS = 3000;       // ... pa na 3 s (hi-res, DSD)
    var RETRY_LIMIT = 75;      // ... ukupno oko 3,5 minuta
    var CACHE = 20;            // talasa u memoriji
    var BAR_PX = 5;            // korak izmedju crta (crta 3 px, razmak 2 px)

    var waves = {};            // url -> { state: loading|wait|ok|none, rms, max, tries, retry }
    var order = [];
    var np = null;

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

    // talas je tu, a DR jos nije izmeren (talas iz ranije verzije, racuna se ponovo): pitaj ponovo, a talas
    // ostaje na ekranu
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

    function addStyle() {
        var css = document.createElement("style");
        css.textContent =
            // talas 40 px: raste navise (red sa formatom fajla se podize za isto toliko, razmak od 5 px do
            // talasa ostaje), donja ivica i dugmici ispod ostaju gde su bili; vreme levo i desno u sredini talasa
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

    // boja odsviranog dela je Material-ova (tema), ostatak je ista boja providnija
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

    // "DR12" na kraju reda sa formatom; Material menja samo tekst tog reda, pa se element dodaje (i
    // vraca ako ga Vue izbaci) u svakom koraku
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
            // lokalni fajlovi, i strimovi kojima je servis VU metra snimio talas (ostalo: "none")
            var w = url ? load(url) : null;
            var on = !!(w && "ok" == w.state);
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
