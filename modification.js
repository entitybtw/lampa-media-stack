/* Lampa media helper.
 *
 * Upstream Lampa always requests ./plugins/modification.js.  This file is
 * loaded as a normal Lampa plugin, so it can use the public Lampa API.
 *
 * Features:
 *   - one-click playback: the best torrent is selected automatically;
 *   - for series the right episode file is selected from a season pack;
 *   - a native "Скачать" button in the player panel sends the current torrent
 *     to the media API, which downloads it into movies/ or series/;
 *   - downloads are protected by a PIN (stored only on the server) entered on
 *     Lampa's numeric on-screen keyboard;
 *   - enables TorrServer GStreamer transcoding when it is available, so
 *     AC3/DTS audio is converted to AAC and the player has sound.
 */
(function () {
  'use strict';

  if (window.__mediaHelperLoaded) return;
  window.__mediaHelperLoaded = true;

  // hls.js is loaded lazily; install the tuning hook before that happens.
  installHlsTuning();

  var API_PORT = (function () {
    try {
      return window.localStorage.getItem('media_api_port') || '8099';
    } catch (e) {
      return '8099';
    }
  })();
  // setup.js writes the LAN address here.  Falling back to location.hostname
  // keeps installations that were configured before this key existed working.
  var API_HOST = (function () {
    try {
      return window.localStorage.getItem('media_api_host') || location.hostname || 'localhost';
    } catch (e) {
      return location.hostname || 'localhost';
    }
  })();
  // External access can publish media-api under a path on the Lampa port
  // (for example /api).  setup.js stores that prefix in media_api_path.
  var API_PATH = (function () {
    try {
      var value = String(window.localStorage.getItem('media_api_path') || '').trim();
      if (!value) return '';
      if (value.charAt(0) !== '/') value = '/' + value;
      return value.replace(/\/+$/, '');
    } catch (e) {
      return '';
    }
  })();
  var API_ORIGIN = (location.protocol === 'https:' ? 'https:' : 'http:') + '//';
  var API_BASE = API_PATH
    ? API_ORIGIN + location.host + API_PATH
    : API_ORIGIN + API_HOST + ':' + API_PORT;
  var TOKEN_KEY = 'media_dl_token';
  var TOKEN_EXP_KEY = 'media_dl_token_exp';
  var VIDEO_RE = /\.(mkv|mp4|avi|m4v|mov|ts|m2ts|wmv|webm|mpg|mpeg|flv)$/i;
  var PIN_TRIES = 10;

  var state = {
    card: null,
    fullCard: null,
    fullActivityId: '',
    currentTorrent: null,
    currentFile: null,
    // The release the user actually opened.  Kept separately from
    // currentTorrent because Lampa re-renders the full card (and the player
    // returns to it) with a new activity id, which used to clear the torrent
    // and made a whole-series download fall back to another tracker.
    preferredTorrent: null,
    preferredTracker: '',
    preferredSource: '',
    autoPickAt: 0,
    autoPickElement: null,
    episodeContext: null,
    localEpisode: null,
    localEpisodeCard: null,
    // The user reached another card button (Download/Autoplay) before the
    // delayed one-click Play fired; do not hijack the screen afterwards.
    autoStartCanceled: false,
    autoStage: null,
    autoMenuAt: 0,
    titleAutoplayOpen: false,
    torrentItems: [],
    fileItems: [],
    torrentTimer: null,
    fileTimer: null,
    stageTimer: null,
    sortRestore: null,
    sortRestoreTimer: null,
    downloading: false,
    authing: false,
    searchingPacks: false,
    uiRetries: 0,
    soundBound: false
  };

  function $(selector, root) {
    return window.jQuery ? window.jQuery(selector, root) : null;
  }

  function pad(value) {
    value = parseInt(value || 0, 10) || 0;
    return (value < 10 ? '0' : '') + value;
  }

  function toast(text, time) {
    try {
      if (window.Lampa && Lampa.Noty) Lampa.Noty.show(text, { time: time || 4000 });
    } catch (e) {
      console.log('media:', text);
    }
  }

  function shortText(text, length) {
    text = String(text || '');
    return text.length > length ? text.slice(0, length - 1) + '…' : text;
  }

  // ------------------------------------------------------------------
  // player: tolerate on-demand HLS stalls
  //
  // The local HLS playlist is produced on demand.  hls.js reports a
  // bufferStalledError whenever the buffer briefly runs dry while ffmpeg is
  // still writing the next fragment.  Lampa treats every hls.js error as a
  // player error, which pollutes the info panel and, after a few nudges,
  // replaces the video with the fatal error screen.  These are informational
  // for a VOD stream, so keep them away from Lampa and nudge the playhead
  // instead when hls.js really gives up.
  // ------------------------------------------------------------------

  var hlsTuned = false;
  var bufferStallRecoveries = 0;

  function isLocalPlayerUrl() {
    try {
      var data = window.Lampa && Lampa.Player && Lampa.Player.playdata && Lampa.Player.playdata();
      return Boolean(data && String(data.url || '').indexOf(API_BASE) === 0);
    } catch (e) {
      return false;
    }
  }

  function recoverBufferStall() {
    var player = window.Lampa && Lampa.PlayerVideo;
    var video = player && player.video && player.video();
    if (!video) return;
    if (bufferStallRecoveries >= 3) return;
    bufferStallRecoveries++;
    var current = Number(video.currentTime) || 0;
    var target = current + 1;
    try {
      var ranges = video.buffered;
      for (var i = 0; i < ranges.length; i++) {
        if (ranges.start(i) > current + 0.05) {
          target = ranges.start(i) + 0.05;
          break;
        }
      }
      if (video.duration && target > video.duration - 1) {
        target = Math.max(0, video.duration - 1);
      }
    } catch (e) {}
    setTimeout(function () {
      try {
        var active = window.Lampa && Lampa.PlayerVideo && Lampa.PlayerVideo.video();
        if (active) Lampa.PlayerVideo.to(target);
      } catch (e) {}
    }, 400);
  }

  function tuneHls(Hls) {
    if (!Hls || !Hls.prototype || Hls.__mediaTuned) return Hls;
    try {
      var trigger = Hls.prototype.trigger;
      if (typeof trigger === 'function') {
        Hls.prototype.trigger = function (event, data) {
          if (event === (Hls.Events && Hls.Events.ERROR) && data && !data.fatal) {
            var details = String(data.details || '');
            // hls.js keeps loading / nudging on its own for these.
            if (
              details === 'bufferStalledError' ||
              details === 'bufferSeekOverHole' ||
              details === 'bufferNudgeOnStall'
            ) {
              return;
            }
          }
          return trigger.apply(this, arguments);
        };
      }
      var config = Hls.DefaultConfig || {};
      var next = {};
      for (var key in config) {
        if (Object.prototype.hasOwnProperty.call(config, key)) next[key] = config[key];
      }
      // A larger forward buffer gives ffmpeg more time to stay ahead.
      next.maxBufferLength = Math.max(Number(next.maxBufferLength) || 30, 60);
      next.maxMaxBufferLength = Math.max(Number(next.maxMaxBufferLength) || 600, 600);
      // hls.js defaults to an unlimited back buffer (Infinity); cap it so a
      // long movie does not keep every played fragment in memory.
      var back = Number(next.backBufferLength);
      next.backBufferLength = isFinite(back) && back > 0 ? Math.max(back, 90) : 90;
      // A seek starts a fresh ffmpeg window, so the first fragment can take
      // many seconds to appear.  hls.js defaults to a 10-second
      // time-to-first-byte and Lampa shows even non-fatal hls.js errors in
      // its info panel; a slow window therefore looked like fragLoadError.
      // Wait for the on-demand fragment instead of retrying it while ffmpeg
      // is still encoding it.
      var fragPolicy = {
        default: {
          maxTimeToFirstByteMs: 62000,
          maxLoadTimeMs: 120000,
          timeoutRetry: { maxNumRetry: 2, retryDelayMs: 500, maxRetryDelayMs: 4000 },
          errorRetry: { maxNumRetry: 6, retryDelayMs: 500, maxRetryDelayMs: 8000 }
        }
      };
      next.fragLoadPolicy = fragPolicy;
      // Older hls.js builds read the flat keys instead of load policies.
      next.fragLoadingTimeOut = Math.max(Number(next.fragLoadingTimeOut) || 0, 62000);
      next.fragLoadingMaxRetry = Math.max(Number(next.fragLoadingMaxRetry) || 0, 6);
      next.fragLoadingRetryDelay = 500;
      Hls.DefaultConfig = next;
      Hls.__mediaTuned = true;
    } catch (e) {}
    return Hls;
  }

  function installHlsTuning() {
    if (!window) return;
    try {
      if (window.Hls) window.__mediaHls = tuneHls(window.Hls);
    } catch (e) {}
    if (hlsTuned) return;
    hlsTuned = true;
    try {
      // hls.js is loaded lazily on the first play.  Catch it as soon as it
      // appears so the instance is created with the tuned config.
      Object.defineProperty(window, 'Hls', {
        configurable: true,
        enumerable: true,
        get: function () { return window.__mediaHls; },
        set: function (value) { window.__mediaHls = tuneHls(value); }
      });
    } catch (e) {}
  }

  function installPlayerErrorFilter() {
    if (!window.Lampa || !Lampa.PlayerVideo || !Lampa.PlayerVideo.listener) return;
    var listener = Lampa.PlayerVideo.listener;
    if (listener.__mediaErrorFilter) return;
    listener.__mediaErrorFilter = true;
    var send = listener.send;
    listener.send = function (name, data) {
      if (name === 'error' && data) {
        var text = String(data.error || '');
        var local = isLocalPlayerUrl();
        if (/bufferStalledError/i.test(text)) {
          // A transient underrun is not an error for an on-demand stream.
          if (!data.fatal) return;
          // hls.js gave up nudging: move the playhead past the hole and keep
          // watching instead of showing the fatal noise screen.
          if (local) {
            recoverBufferStall();
            return;
          }
        }
        // hls.js retries non-fatal fragment failures itself.  Lampa shows
        // every error in its info panel, including these, so an on-demand
        // fragment that is still being encoded looked like a playback error.
        if (local && !data.fatal &&
            /(fragLoadError|fragLoadTimeOut|fragParsingError)/i.test(text)) {
          return;
        }
      }
      return send.apply(this, arguments);
    };
    try {
      if (Lampa.Player && Lampa.Player.listener) {
        Lampa.Player.listener.follow('start', function () {
          bufferStallRecoveries = 0;
        });
      }
    } catch (e) {}
  }

  // ------------------------------------------------------------------
  // titles, transliteration and episode detection
  // ------------------------------------------------------------------

  var TRANSLIT = {
    а: 'a', б: 'b', в: 'v', г: 'g', д: 'd', е: 'e', ё: 'e', ж: 'zh',
    з: 'z', и: 'i', й: 'y', к: 'k', л: 'l', м: 'm', н: 'n', о: 'o',
    п: 'p', р: 'r', с: 's', т: 't', у: 'u', ф: 'f', х: 'h', ц: 'ts',
    ч: 'ch', ш: 'sh', щ: 'sch', ъ: '', ы: 'y', ь: '', э: 'e', ю: 'yu',
    я: 'ya', і: 'i', ї: 'yi', є: 'ye', ґ: 'g'
  };

  function translit(text) {
    return String(text || '').replace(/[А-яЁёІіЇїЄєҐґ]/g, function (ch) {
      var lower = ch.toLowerCase();
      var value = TRANSLIT[lower];
      if (value === undefined) return ch;
      return ch === lower ? value : value.charAt(0).toUpperCase() + value.slice(1);
    });
  }

  function decodeEntities(text) {
    return String(text || '')
      .replace(/&#x([0-9a-f]+);/gi, function (m, hex) {
        try { return String.fromCharCode(parseInt(hex, 16)); } catch (e) { return m; }
      })
      .replace(/&#(\d+);/g, function (m, dec) {
        try { return String.fromCharCode(parseInt(dec, 10)); } catch (e) { return m; }
      })
      .replace(/&quot;/gi, '"')
      .replace(/&apos;/gi, "'")
      .replace(/&lt;/gi, '<')
      .replace(/&gt;/gi, '>')
      .replace(/&nbsp;/gi, ' ')
      .replace(/&amp;/gi, '&');
  }

  function normalizeText(text) {
    return translit(decodeEntities(text).replace(/<[^>]*>/g, ' '))
      .toLowerCase()
      .replace(/&/g, ' and ')
      .replace(/[^a-z0-9]+/g, ' ')
      .replace(/\s+/g, ' ')
      .trim();
  }

  var STOP_WORDS = {
    the: 1, a: 1, an: 1, and: 1, of: 1, in: 1, on: 1, to: 1, for: 1,
    with: 1, at: 1, by: 1, from: 1, is: 1, it: 1,
    uhd: 1, '4k': 1, '2160p': 1, '1080p': 1, '1080i': 1, '720p': 1,
    '576p': 1, '480p': 1, web: 1, webdl: 1, webrip: 1, bdrip: 1,
    bdremux: 1, bluray: 1, hdtv: 1, dvdrip: 1, hdr: 1, hdr10: 1,
    dv: 1, dolbyvision: 1, hevc: 1, avc: 1, x264: 1, x265: 1, h264: 1,
    h265: 1, aac: 1, ac3: 1, eac3: 1, dts: 1, truehd: 1, atmos: 1,
    '10bit': 1, '8bit': 1, rus: 1, eng: 1, ukr: 1, sub: 1, mvo: 1,
    dvo: 1, avo: 1, p: 1, pm: 1, pd: 1, pdu: 1, lm: 1,
    лицензия: 1, дубляж: 1, многоголосый: 1, одноголосый: 1, озвучка: 1,
    сезон: 1, season: 1, s: 1, e: 1, ep: 1, episode: 1, серия: 1,
    эпизод: 1, выпуск: 1, sample: 1, trailer: 1, teaser: 1,
    sezon: 1, seriya: 1, epizod: 1, vypusk: 1, dublyazh: 1,
    mnogogolosiy: 1, odnogolosiy: 1, ozvuchka: 1, licenziya: 1
  };

  function titleTokens(text) {
    var parts = normalizeText(text).split(' ');
    var out = [];
    for (var i = 0; i < parts.length; i++) {
      var token = parts[i];
      if (token.length < 2) continue;
      if (STOP_WORDS[token]) continue;
      if (/^(19|20)\d{2}$/.test(token)) continue;
      if (/^\d+$/.test(token)) continue;
      if (out.indexOf(token) === -1) out.push(token);
    }
    return out;
  }

  function significantWords(text) {
    var parts = String(text || '').split(' ');
    var out = [];
    for (var i = 0; i < parts.length; i++) {
      var word = parts[i];
      if (!word) continue;
      if (/^(19|20)\d{2}$/.test(word)) continue;
      if (/^s\d{1,2}(e\d{1,3})?$/.test(word)) continue;
      if (/^e\d{1,3}$/.test(word)) continue;
      if (/^\d{1,3}x\d{1,3}$/.test(word)) continue;
      if (/^\d+$/.test(word)) continue;
      if (STOP_WORDS[word]) continue;
      out.push(word);
    }
    return out;
  }

  // A release whose leading title is exactly the requested show, ignoring
  // year/quality/episode noise.  Used to drop look-alikes such as
  // "Кухня по-турецки" or "Императорская кухня" when a real match exists.
  function exactTitleMatch(element, card) {
    if (!element || !card) return false;
    var first = String(element.Title || '').split(/\s+\/\s+|\s+\|\s+/)[0];
    // Drop a leading language marker ("RU: ...") and any bracketed release
    // metadata ("(2012-2013)", "[S1-6]", "{...}") plus the releaser suffix.
    first = first.replace(/^\s*[a-zа-яё]{2,6}\s*:\s*/i, ' ');
    first = first.split(/[\(\[\{]/)[0];
    first = first.replace(/\s+(?:от|from)\s+.*$/i, ' ');
    var headWords = significantWords(normalizeText(first));
    if (!headWords.length) return false;
    var candidates = [card.title, card.original_title, card.name, card.original_name];
    for (var i = 0; i < candidates.length; i++) {
      var candidate = candidates[i];
      if (!candidate) continue;
      var needed = significantWords(normalizeText(candidate));
      if (!needed.length || needed.length !== headWords.length) continue;
      var same = true;
      for (var j = 0; j < needed.length; j++) {
        if (headWords.indexOf(needed[j]) < 0) { same = false; break; }
      }
      if (same) return true;
    }
    return false;
  }

  function relevanceScore(element, card) {    if (!element || !card) return 0;
    var raw = normalizeText(element.Title);
    var tokens = titleTokens(element.Title);
    if (!raw || !tokens.length) return 0;

    // The first " / "-separated segment is normally the release's own title.
    // Comparing against it catches spin-offs and unrelated films that merely
    // mention the requested word later in their description.
    var head = normalizeText(String(element.Title || '').split(/\s+\/\s+|\s+\|\s+/)[0]);

    var best = 0;
    var candidates = [card.title, card.original_title, card.name, card.original_name];
    for (var i = 0; i < candidates.length; i++) {
      var candidate = candidates[i];
      if (!candidate) continue;
      var candidateNorm = normalizeText(candidate);
      var needed = titleTokens(candidate);
      if (!needed.length) continue;
      var hits = 0;
      for (var j = 0; j < needed.length; j++) {
        if (tokens.indexOf(needed[j]) >= 0) hits++;
      }
      var score = hits / needed.length;

      var phrasePos = candidateNorm ? raw.indexOf(candidateNorm) : -1;
      if (phrasePos >= 0) {
        score += 0.35;
        var wordsBefore = phrasePos === 0
          ? 0
          : raw.slice(0, phrasePos).trim().split(' ').filter(Boolean).length;
        // A real title appears at the beginning.  A word buried after a
        // genre list ("... итальянская кухня") is almost always a false hit.
        if (wordsBefore === 0) score += 0.3;
        else if (wordsBefore <= 2) score += 0.1;
        else if (wordsBefore >= 6) score -= 0.5;
        else score -= 0.15;
      }

      if (head && candidateNorm) {
        var headPos = head.indexOf(candidateNorm);
        if (headPos === 0) {
          var after = significantWords(head.slice(candidateNorm.length));
          if (!after.length) {
            score = Math.max(score, 1.45);
          } else {
            // The requested title is only the prefix of a different show
            // ("Кухня. Война за отель"): keep it below an exact match.
            score = Math.min(score, Math.max(0.6, 1.0 - after.length * 0.1));
          }
        } else if (headPos > 0) {
          var before = significantWords(head.slice(0, headPos));
          // "Императорская кухня" / "Адская кухня": the requested word is a
          // modifier of a different title, not the title itself.
          if (before.length) score = Math.min(score, 1.15);
        }
      }

      if (score > best) best = score;
    }

    var year = String(card.release_date || card.first_air_date || '').slice(0, 4);
    if (year && raw.indexOf(year) >= 0) best += 0.15;
    return Math.min(best, 1.5);
  }

  function parseEpisodeName(raw) {
    var text = ' ' + String(raw || '').replace(/_/g, ' ').replace(/[\[\](){}]/g, ' ') + ' ';
    var lower = text.toLowerCase();
    var out = { season: null, episode: null };

    // Ordered from the most specific to the loosest.  Each pattern captures
    // season and episode together, so "S01E02", "1x02", "Season 1 Episode 2"
    // and "1 сезон 2 серия" all land in the same place.  JavaScript's \b is
    // ASCII-only, so Cyrillic needs an explicit non-letter boundary.
    var both = [
      /(?:^|[^a-z0-9а-яё])s(?:eason)?\s*(\d{1,2})\s*[\s.\-]*(?:e|ep|episode|выпуск|серия|эпизод)\s*(\d{1,3})(?![0-9])/i,
      /(?:^|[^a-z0-9а-яё])(\d{1,2})\s*[xх]\s*(\d{1,3})(?![0-9])/i,
      /(?:^|[^a-z0-9а-яё])(?:season|сезон)\s*(\d{1,2})\s*[\s.\-]*(?:episode|ep|e|серия|эпизод|выпуск)\s*(\d{1,3})(?![0-9])/i,
      /(?:^|[^a-z0-9а-яё])s(\d{1,2})[\s.\-]*(\d{2,3})(?![0-9])/i,
      /(?:^|[^a-z0-9а-яё])(\d{1,2})\s*(?:season|сезон)\s*(\d{1,3})\s*(?:episode|серия|эпизод|выпуск)/i,
      /(?:^|[^a-z0-9а-яё])(\d{1,2})\s*[.\-]\s*(\d{2})(?![0-9p])/i,
      /(?:^|[^a-z0-9а-яё])s(\d{1,2})\s*[\(\[]\s*(\d{1,3})(?![0-9])/i
    ];
    for (var i = 0; i < both.length; i++) {
      var match = lower.match(both[i]);
      if (match) {
        out.season = parseInt(match[1], 10);
        out.episode = parseInt(match[2], 10);
        break;
      }
    }

    if (out.season === null) {
      var seasonMatch = lower.match(/(?:^|[^a-z0-9а-яё])(?:season|сезон)\s*(\d{1,2})(?![0-9])/i) ||
                        lower.match(/(?:^|[^a-z0-9а-яё])(\d{1,2})\s*(?:season|сезон)(?![0-9])/i) ||
                        lower.match(/(?:^|[^a-z0-9а-яё])s(\d{1,2})(?![0-9])/i) ||
                        lower.match(/(?:^|[^a-z0-9а-яё])(?:season|сезон\w*)\s*(\d{1,2})\s*-\s*(\d{1,2})(?![0-9])/i) ||
                        lower.match(/(?:^|[^a-z0-9а-яё])(\d{1,2})\s*-\s*(\d{1,2})\s*(?:season|сезон\w*)(?![0-9])/i);
      if (seasonMatch) out.season = parseInt(seasonMatch[1], 10);
    }

    if (out.episode === null) {
      var episodeMatch = lower.match(/(?:^|[^a-z0-9а-яё])(?:e|ep|episode)\s*[.\-]?\s*(\d{1,3})(?![0-9])/i) ||
                         lower.match(/(?:^|[^a-z0-9а-яё])(?:серия|эпизод|выпуск)\s*[.\-]?\s*(\d{1,3})(?![0-9])/i) ||
                         lower.match(/(?:^|[^a-z0-9а-яё])(\d{1,3})\s*(?:серия|серии|эпизод\w*|выпуск\w*)(?![0-9])/i) ||
                         lower.match(/(?:^|[^a-z0-9а-яё])(\d{1,3})\s*(?:of|из)\s*\d{1,3}/i);
      if (episodeMatch) out.episode = parseInt(episodeMatch[1], 10);
    }

    // Bare episode numbers used by anime / TV rips: "02. Name", "[02]",
    // "Name - 02".
    if (out.episode === null) {
      var leading = lower.match(/^\s*(\d{1,3})\s*[.\-]/);
      if (leading && !/^\s*(?:19|20)\d{2}(?![0-9])/.test(lower)) {
        out.episode = parseInt(leading[1], 10);
      }
    }
    if (out.episode === null) {
      var anime = lower.match(/(?:^|\s)(\d{1,3})\.\s+\S/);
      if (anime && !/^\s*(?:19|20)\d{2}(?![0-9])/.test(lower)) {
        out.episode = parseInt(anime[1], 10);
      }
    }
    if (out.episode === null) {
      var bracket = lower.match(/\[\s*(\d{1,3})\s*\]/);
      if (bracket) out.episode = parseInt(bracket[1], 10);
    }
    if (out.episode === null) {
      var dash = lower.match(/\s-\s*(\d{1,3})(?=\s|\[|\(|\.|$)/);
      if (dash) out.episode = parseInt(dash[1], 10);
    }
    if (out.episode === null) {
      var tail = lower.match(/\s-\s*(\d{1,3})\s*$/);
      if (tail) out.episode = parseInt(tail[1], 10);
    }

    return out;
  }

  /**
   * Parse a torrent file path, not just a bare file name.  Many packs store
   * files as "Season 1/01.mkv", "Сезон 3/07.avi" or "1 сезон/5 серия.mkv":
   * the season lives in the parent folder while the episode is the file name.
   * Splitting the last segment from its folder recovers both.
   */
  function parseEpisodePath(raw) {
    var path = String(raw || '').replace(/_/g, ' ').replace(/\\/g, '/');
    var parts = path.split('/').filter(Boolean);
    var file = parts.length ? parts[parts.length - 1] : path;
    var folder = parts.length > 1 ? parts[parts.length - 2] : '';

    var parsed = parseEpisodeName(file);
    if (parsed.season === null && folder) {
      var folderParsed = parseEpisodeName(folder);
      if (folderParsed.season !== null) parsed.season = folderParsed.season;
      if (parsed.episode === null && folderParsed.episode !== null) parsed.episode = folderParsed.episode;
    }
    return parsed;
  }

  /**
   * Season packs are titled in many ways:
   *   "S1E1-151 of 151"          full series
   *   "S5E1-22 of 22"            season pack
   *   "S1 / Серия 1-23 (23)"     season pack, Russian
   *   "S01-S09"                  multi-season pack
   *   "S1-7E1-151 of 151"        multi-season pack with episodes
   *   "1 сезон / 1-23 серии"     season pack, Russian
   *   "E01-E13"                  anime season pack
   *   "S01"                      season pack without an episode range
   * Return the covered seasons/episodes so scoring can tell a real pack
   * from a single wrong episode.  Unknown values are null.
   */
  function torrentPackInfo(raw) {
    var title = ' ' + decodeEntities(raw).replace(/_/g, ' ')
      .replace(/[–—−]/g, '-').replace(/\s+/g, ' ') + ' ';
    var B = '(?:^|[^a-z0-9а-яё])';
    var m;

    function pack(season, from, to, opts) {
      opts = opts || {};
      var seasonTo = opts.seasonTo !== undefined ? opts.seasonTo : season;
      var full = !!opts.full;
      if (season !== null && seasonTo !== null && seasonTo > season) full = true;
      if (to !== null && to >= 100) full = true;
      return {
        season: season,
        seasonTo: seasonTo,
        from: from,
        to: to,
        full: full,
        pack: true,
        unknownRange: from === null || to === null
      };
    }

    // Multi-season range with episode range: S1-7E1-151, S01-S09E01-E24.
    m = title.match(new RegExp(B + 's(\\d{1,2})\\s*-\\s*s?(\\d{1,2})\\s*e\\s*(\\d{1,3})\\s*-\\s*e?\\s*(\\d{1,3})(?![0-9])', 'i'));
    if (m) {
      return pack(parseInt(m[1], 10), parseInt(m[3], 10), parseInt(m[4], 10), {
        seasonTo: parseInt(m[2], 10), full: true
      });
    }

    // Russian "1 сезон 1-23 серии" / "Season 1, episodes 1-23".
    m = title.match(/(?:^|[^a-z0-9а-яё])(\d{1,2})\s*(?:season|сезон\w*)[^a-z0-9а-яё]{0,8}(\d{1,3})\s*-\s*(\d{1,3})\s*(?:серия|серии|эпизод\w*|выпуск\w*|episodes?)(?![0-9])/i);
    if (m) {
      return pack(parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10));
    }

    // Multi-season range: S01-S09, S1 - S7, Seasons 1-9, 1-9 сезон.
    m = title.match(new RegExp(B + 's(\\d{1,2})\\s*-\\s*s?(\\d{1,2})(?![0-9])', 'i')) ||
        title.match(/(?:^|[^a-z0-9а-яё])(?:seasons?|сезон\w*)\s*(\d{1,2})\s*-\s*(\d{1,2})(?![0-9])(?!\s*(?:серия|серии|эпизод|выпуск|episodes?))/i) ||
        title.match(/(?:^|[^a-z0-9а-яё])(\d{1,2})\s*-\s*(\d{1,2})\s*(?:seasons?|сезон\w*)(?![0-9])/i);
    if (m) {
      var firstSeason = parseInt(m[1], 10);
      var lastSeason = parseInt(m[2], 10);
      // "Season 1-23" is almost always episodes 1-23 of season 1, not 23
      // seasons; real multi-season packs rarely go past ~20 seasons.
      if (lastSeason > 20) return pack(firstSeason, 1, lastSeason);
      return pack(firstSeason, 1, 999, {
        seasonTo: lastSeason, full: true
      });
    }

    // Single-season episode range: S01E01-10, S01E01-E10, S01 / 1-23.
    m = title.match(new RegExp(B + 's(\\d{1,2})\\s*e\\s*(\\d{1,3})\\s*-\\s*e?\\s*(\\d{1,3})(?![0-9])', 'i')) ||
        title.match(new RegExp(B + 's(\\d{1,2})\\s*[\\/|]\\s*(?:серия|серии|эпизод\\w*|выпуск\\w*|e)?\\s*(\\d{1,3})\\s*-\\s*(\\d{1,3})(?![0-9])', 'i')) ||
        title.match(new RegExp(B + 's(\\d{1,2})\\s*[\\(\\[]?\\s*(\\d{1,3})\\s*-\\s*(\\d{1,3})(?![0-9])', 'i'));
    if (m) {
      return pack(parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10));
    }

    // 5x01-05 or 5x01-5x05.
    m = title.match(new RegExp(B + '(\\d{1,2})\\s*x\\s*(\\d{1,3})\\s*-\\s*(?:(\\d{1,2})\\s*x\\s*)?(\\d{1,3})(?![0-9])', 'i'));
    if (m) {
      return pack(parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[4], 10));
    }

    // Season + Russian episode range: "Сезон 5, серии 1-22", "5 сезон 1-22".
    m = title.match(/(?:^|[^a-z0-9а-яё])(?:season|сезон\w*)\s*(\d{1,2})[^a-z0-9а-яё]{0,8}(?:серия|серии|эпизод\w*|выпуск\w*|episodes?)\s*(\d{1,3})\s*-\s*(\d{1,3})(?![0-9])/i) ||
        title.match(/(?:^|[^a-z0-9а-яё])(\d{1,2})\s*(?:season|сезон\w*)[^a-z0-9а-яё]{0,8}(\d{1,3})\s*-\s*(\d{1,3})(?![0-9])/i);
    if (m) {
      return pack(parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10));
    }

    // Episode range without a season: E01-E13, "Серии 1-13", "1-13 of 13".
    m = title.match(new RegExp(B + 'e\\s*(\\d{1,3})\\s*-\\s*e?\\s*(\\d{1,3})(?![0-9])', 'i')) ||
        title.match(/(?:^|[^a-z0-9а-яё])(?:серия|серии|эпизод\w*|выпуск\w*|episodes?)\s*(\d{1,3})\s*-\s*(\d{1,3})(?![0-9])/i) ||
        title.match(/(?:^|[^a-z0-9а-яё])(\d{1,3})\s*-\s*(\d{1,3})\s*(?:of|из)\s*(\d{1,3})(?![0-9])/i);
    if (m) {
      return pack(null, parseInt(m[1], 10), parseInt(m[2], 10));
    }

    // Season pack without an episode range: "S01", "Season 5", "5 сезон".
    // The negative lookahead keeps S01E01 and S01-09 out of this branch.
    m = title.match(new RegExp(B + 's(\\d{1,2})(?![0-9])(?!\\s*[eexх]\\s*\\d)(?!\\s*-\\s*\\d)', 'i')) ||
        title.match(/(?:^|[^a-z0-9а-яё])(?:season|сезон\w*)\s*(\d{1,2})(?![0-9])/i) ||
        title.match(/(?:^|[^a-z0-9а-яё])(\d{1,2})\s*(?:season|сезон\w*)(?![0-9])/i);
    if (m) {
      return pack(parseInt(m[1], 10), null, null);
    }

    if (/(?:все\s+сезоны|все\s+серии|all\s+seasons|complete\s+(?:series|collection)|полный\s+сериал|весь\s+сериал|полный\s+сборник)/i.test(title)) {
      return pack(1, 1, 999, { seasonTo: 999, full: true });
    }
    return null;
  }

  // Russian voiceover markers ("Dub", "MVO", "DVO", "ПМ", "многоголосый",
  // "дубляж", "лицензия", "Rus" ...) and explicit foreign-only audio.
  var RUS_AUDIO_RE = /(?:^|[^a-zа-яё0-9])(?:dub|dvo|mvo|avo|пм|пд|многоголос\w*|дубляж\w*|дублирован\w*|озвучк\w*|лицензи\w*|русск\w*|rus|ru)(?=[^a-zа-яё0-9]|$)/i;
  var FOREIGN_AUDIO_RE = /(?:^|[^a-zа-яё0-9])(?:french|german|spanish|italian|japanese|korean|chinese|polish|czech|hungarian|turkish|ukrainian|eng(?:lish)?|ita|jpn|kor|chi|ger|fre|spa)(?=[^a-zа-яё0-9]|$)/i;

  // Languages a tracker release or an embedded track can advertise.  Only
  // unambiguous tags are used: a bare "it"/"es" would also match ordinary
  // English words, so the list relies on three-letter codes and names.
  // "Dub/MVO/DVO" and Russian words are Russian, as trackers use them for
  // the Russian voice-over even when the release itself is foreign.
  var LANGUAGE_DEFS = [
    { code: 'ru', title: 'Русский', short: 'RU', re: /(?:^|[^a-zа-яё0-9])(?:rus|ru|russian|русск[a-zа-яё]*|рус[a-zа-яё]*|дубл[a-zа-яё]*|многоголос[a-zа-яё]*|озвучк[a-zа-яё]*|лицензи[a-zа-яё]*|dub|dvo|mvo|avo)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'uk', title: 'Украинский', short: 'UK', re: /(?:^|[^a-zа-яё0-9])(?:ukr|ukrainian|укр[a-zа-яё]*|украин[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'en', title: 'Английский', short: 'EN', re: /(?:^|[^a-zа-яё0-9])(?:eng|english|англ[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'pl', title: 'Польский', short: 'PL', re: /(?:^|[^a-zа-яё0-9])(?:pol|polish|polski|польск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'de', title: 'Немецкий', short: 'DE', re: /(?:^|[^a-zа-яё0-9])(?:ger|deu|german|deutsch|немецк[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'fr', title: 'Французский', short: 'FR', re: /(?:^|[^a-zа-яё0-9])(?:fre|fra|french|francais|français|француз[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'es', title: 'Испанский', short: 'ES', re: /(?:^|[^a-zа-яё0-9])(?:spa|spanish|espanol|español|испан[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'it', title: 'Итальянский', short: 'IT', re: /(?:^|[^a-zа-яё0-9])(?:ita|italian|italiano|итальян[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'pt', title: 'Португальский', short: 'PT', re: /(?:^|[^a-zа-яё0-9])(?:por|portuguese|portugues|português|португ[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'tr', title: 'Турецкий', short: 'TR', re: /(?:^|[^a-zа-яё0-9])(?:tur|turkish|turkce|türkçe|турецк[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'ja', title: 'Японский', short: 'JA', re: /(?:^|[^a-zа-яё0-9])(?:jpn|japanese|nihongo|японск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'ko', title: 'Корейский', short: 'KO', re: /(?:^|[^a-zа-яё0-9])(?:kor|korean|корейск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'zh', title: 'Китайский', short: 'ZH', re: /(?:^|[^a-zа-яё0-9])(?:chi|zho|chinese|mandarin|китайск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'cs', title: 'Чешский', short: 'CS', re: /(?:^|[^a-zа-яё0-9])(?:cze|ces|czech|чешск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'hu', title: 'Венгерский', short: 'HU', re: /(?:^|[^a-zа-яё0-9])(?:hun|hungarian|венгерск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'nl', title: 'Нидерландский', short: 'NL', re: /(?:^|[^a-zа-яё0-9])(?:dut|nld|dutch|нидерландск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'sv', title: 'Шведский', short: 'SV', re: /(?:^|[^a-zа-яё0-9])(?:swe|swedish|шведск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'da', title: 'Датский', short: 'DA', re: /(?:^|[^a-zа-яё0-9])(?:dan|danish|датск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'no', title: 'Норвежский', short: 'NO', re: /(?:^|[^a-zа-яё0-9])(?:norwegian|norsk|норвежск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'fi', title: 'Финский', short: 'FI', re: /(?:^|[^a-zа-яё0-9])(?:fin|finnish|финск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'ro', title: 'Румынский', short: 'RO', re: /(?:^|[^a-zа-яё0-9])(?:rum|ron|romanian|румынск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'el', title: 'Греческий', short: 'EL', re: /(?:^|[^a-zа-яё0-9])(?:gre|ell|greek|греческ[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'he', title: 'Иврит', short: 'HE', re: /(?:^|[^a-zа-яё0-9])(?:heb|hebrew|иврит[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'ar', title: 'Арабский', short: 'AR', re: /(?:^|[^a-zа-яё0-9])(?:ara|arabic|арабск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'hi', title: 'Хинди', short: 'HI', re: /(?:^|[^a-zа-яё0-9])(?:hin|hindi|хинди)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'th', title: 'Тайский', short: 'TH', re: /(?:^|[^a-zа-яё0-9])(?:tha|thai|тайск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'vi', title: 'Вьетнамский', short: 'VI', re: /(?:^|[^a-zа-яё0-9])(?:vie|vietnamese|вьетнамск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'id', title: 'Индонезийский', short: 'ID', re: /(?:^|[^a-zа-яё0-9])(?:ind|indonesian|индонезийск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'kk', title: 'Казахский', short: 'KK', re: /(?:^|[^a-zа-яё0-9])(?:kaz|kazakh|казахск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i },
    { code: 'be', title: 'Белорусский', short: 'BE', re: /(?:^|[^a-zа-яё0-9])(?:bel|belarusian|белорусск[a-zа-яё]*)(?=[^a-zа-яё0-9]|$)/i }
  ];

  var LANGUAGE_BY_CODE = {};
  var LANGUAGE_ALIASES = {
    rus: 'ru', ukr: 'uk', eng: 'en', pol: 'pl', ger: 'de', deu: 'de',
    fre: 'fr', fra: 'fr', spa: 'es', ita: 'it', por: 'pt', tur: 'tr',
    jpn: 'ja', kor: 'ko', chi: 'zh', zho: 'zh', cze: 'cs', ces: 'cs',
    hun: 'hu', dut: 'nl', nld: 'nl', swe: 'sv', dan: 'da', nor: 'no',
    nob: 'no', nno: 'no', fin: 'fi', rum: 'ro', ron: 'ro', gre: 'el',
    ell: 'el', heb: 'he', ara: 'ar', hin: 'hi', tha: 'th', vie: 'vi',
    ind: 'id', kaz: 'kk', bel: 'be'
  };
  (function () {
    for (var i = 0; i < LANGUAGE_DEFS.length; i++) {
      LANGUAGE_BY_CODE[LANGUAGE_DEFS[i].code] = LANGUAGE_DEFS[i];
    }
  })();

  function languageDef(code) {
    return LANGUAGE_BY_CODE[String(code || '').toLowerCase()] || null;
  }

  function normalizeLanguageCode(code) {
    code = String(code || '').trim().toLowerCase();
    if (!code) return '';
    if (LANGUAGE_BY_CODE[code]) return code;
    return LANGUAGE_ALIASES[code] || '';
  }

  // Every language advertised by a release name.  A release can carry several
  // voice-over tags ("RUS + ENG"), so callers get the whole set.
  function releaseLanguageMap(text) {
    text = String(text || '');
    var out = {};
    if (!text) return out;
    for (var i = 0; i < LANGUAGE_DEFS.length; i++) {
      if (LANGUAGE_DEFS[i].re.test(text)) out[LANGUAGE_DEFS[i].code] = true;
    }
    return out;
  }

  function releaseLanguageKeys(text) {
    var map = releaseLanguageMap(text);
    var out = [];
    for (var code in map) {
      if (Object.prototype.hasOwnProperty.call(map, code)) out.push(code);
    }
    return out;
  }

  // Language of one embedded/sidecar track label or ISO code ("rus", "ENG",
  // "Русский · Forced").  Exact ISO codes win over free-form words.
  function languageCodeFromText(value) {
    var text = String(value || '').toLowerCase();
    if (!text) return '';
    var tokens = text.split(/[^a-zа-яё0-9]+/);
    for (var i = 0; i < tokens.length; i++) {
      var token = tokens[i];
      if (!token) continue;
      if (LANGUAGE_BY_CODE[token]) return token;
      if (LANGUAGE_ALIASES[token]) return LANGUAGE_ALIASES[token];
    }
    for (var j = 0; j < LANGUAGE_DEFS.length; j++) {
      if (LANGUAGE_DEFS[j].re.test(text)) return LANGUAGE_DEFS[j].code;
    }
    return '';
  }

  function originalLanguageOf(card) {
    return normalizeLanguageCode(card && card.original_language);
  }

  // Does one release satisfy the chosen voice-over language?  Used both for
  // scoring and for narrowing the source list before auto-pick.
  function releaseAudioMatches(raw, card, pref) {
    pref = String(pref || 'ru');
    if (pref === 'any') return true;
    var langs = releaseLanguageMap(raw);
    var keys = releaseLanguageKeys(raw);
    if (pref === 'ru') {
      if (isRussianOrigin(card)) return true;
      return Boolean(langs.ru);
    }
    if (pref === 'original') {
      if (isRussianOrigin(card)) return true;
      var original = originalLanguageOf(card);
      if (original && langs[original]) return true;
      // No audio tag at all usually means the untouched original track.
      if (!keys.length) return true;
      // "RUS + ENG" still has the original audio; "RUS only" does not.
      return !(langs.ru && keys.length === 1);
    }
    return Boolean(langs[pref]);
  }

  function isJunkFile(name) {
    return /\b(sample|trailer|teaser|featurette|interview|bonus|extras?|deleted|behind|making|обзор|реклама|трейлер)\b/i.test(String(name || ''));
  }

  function isSeries(card) {
    if (!card) return false;
    if (String(card.media_type || '').toLowerCase() === 'tv') return true;
    return Boolean(
      card.first_air_date ||
      card.number_of_seasons ||
      (card.seasons && card.seasons.length) ||
      (card.name && (card.original_name || card.first_air_date))
    );
  }

  // A release that carries season/episode semantics.  A series card must not
  // accept a same-named movie ("Кухня / The Kitchen (2023)") just because the
  // title matches.
  function looksEpisodic(element) {
    var title = String(element && element.Title || '');
    if (!title) return false;
    if (torrentPackInfo(title)) return true;
    return /\bs\d{1,2}[\s._-]*e\d{1,3}\b/i.test(title) ||
           /\b\d{1,2}x\d{2,3}\b/i.test(title) ||
           /(?:^|[^a-zа-яё0-9])(?:season|сезон|серия|серии|эпизод|episode|выпуск)(?=[^a-zа-яё0-9]|$)/i.test(title);
  }

  // A show whose original language is Russian already carries Russian audio
  // in every release, so requiring an explicit RUS/MVO tag would discard the
  // correct torrent (Кухня, Слово пацана, ...).
  function isRussianOrigin(card) {
    if (!card) return false;
    var langs = [];
    if (card.original_language) langs.push(card.original_language);
    if (card.languages && card.languages.length) langs = langs.concat(card.languages);
    if (card.spoken_languages && card.spoken_languages.length) {
      for (var i = 0; i < card.spoken_languages.length; i++) {
        var spoken = card.spoken_languages[i];
        if (spoken && spoken.iso_639_1) langs.push(spoken.iso_639_1);
      }
    }
    var countries = [];
    if (card.origin_country && card.origin_country.length) countries = countries.concat(card.origin_country);
    if (card.production_countries && card.production_countries.length) {
      for (var j = 0; j < card.production_countries.length; j++) {
        var country = card.production_countries[j];
        if (country && country.iso_3166_1) countries.push(country.iso_3166_1);
      }
    }
    for (var k = 0; k < langs.length; k++) {
      if (String(langs[k] || '').toLowerCase() === 'ru') return true;
    }
    // Fallback for cards that only expose the country (RU / SU).
    for (var n = 0; n < countries.length; n++) {
      var code = String(countries[n] || '').toUpperCase();
      if (code === 'RU' || code === 'SU' || code === 'URS') return true;
    }
    return false;
  }

  function activeComponent() {
    try {
      var active = Lampa.Activity.active();
      return active ? active.component : '';
    } catch (e) {
      return '';
    }
  }

  function setStage(stage, timeout) {
    state.autoStage = stage;
    clearTimeout(state.stageTimer);
    if (timeout) {
      state.stageTimer = setTimeout(function () {
        if (state.autoStage === stage) state.autoStage = null;
      }, timeout);
    }
  }

  function clearStage() {
    state.autoStage = null;
    state.autoMenuAt = 0;
    clearTimeout(state.torrentTimer);
    clearTimeout(state.fileTimer);
    clearTimeout(state.stageTimer);
  }

  function cardFromElement(element) {
    return (element && element.card) || state.card || null;
  }

  // The card attached to a torrent element is often a trimmed copy
  // (id/source/title only).  The full component card in state.card carries
  // original_language, origin_country and seasons, which the whole-series
  // search needs.  Prefer whichever card is richer.
  function richerCard(primary, fallback) {
    var fields = [
      'original_language', 'origin_country', 'seasons', 'number_of_seasons',
      'genres', 'first_air_date', 'release_date', 'original_name',
      'original_title', 'name', 'title', 'media_type'
    ];
    function score(card) {
      if (!card) return -1;
      var total = 0;
      for (var i = 0; i < fields.length; i++) {
        var value = card[fields[i]];
        if (value === undefined || value === null || value === '') continue;
        if (Array.isArray(value) && !value.length) continue;
        total++;
      }
      return total;
    }
    return score(primary) >= score(fallback) ? (primary || fallback) : fallback;
  }

  function torrentSource(torrent) {
    torrent = torrent || {};
    return String(torrent.MagnetUri || torrent.Link || '').trim();
  }

  // The release the user is browsing/playing.  currentTorrent is cleared when
  // the full card re-renders, but the tracker preference must survive so a
  // whole-series download stays on the same tracker.
  function preferredTorrentElement() {
    return state.currentTorrent || state.preferredTorrent || null;
  }

  function preferredTrackerName() {
    var torrent = preferredTorrentElement();
    return String((torrent && torrent.Tracker) || state.preferredTracker || '').trim();
  }

  function preferredTorrentSource() {
    return torrentSource(preferredTorrentElement()) || String(state.preferredSource || '').trim();
  }

  function clearTorrentState() {
    state.currentTorrent = null;
    state.currentFile = null;
    state.preferredTorrent = null;
    state.preferredTracker = '';
    state.preferredSource = '';
    state.autoPickAt = 0;
    state.autoPickElement = null;
    clearStage();
  }

  function hasTorrent() {
    return Boolean(torrentSource(state.currentTorrent));
  }

  function buildPayload() {
    var torrent = preferredTorrentElement() || {};
    var file = state.currentFile || {};
    var card = richerCard(state.fullCard, richerCard(state.card, cardFromElement(file))) || {};
    var source = torrentSource(torrent);
    if (!source) return null;

    var season = file.season;
    var episode = file.episode;
    if (state.episodeContext) {
      if (season === undefined || season === null) season = state.episodeContext.season;
      if (episode === undefined || episode === null) episode = state.episodeContext.episode;
    }

    return {
      magnet: source,
      title: torrent.Title || file.title || card.title || card.name || '',
      file: file.path_human || file.path || file.title || '',
      season: season === undefined ? null : season,
      episode: episode === undefined ? null : episode,
      card: {
        id: card.id,
        source: card.source,
        imdb_id: card.imdb_id,
        title: card.title,
        name: card.name,
        original_title: card.original_title,
        original_name: card.original_name,
        release_date: card.release_date,
        first_air_date: card.first_air_date,
        number_of_seasons: card.number_of_seasons,
        original_language: card.original_language,
        origin_country: card.origin_country,
        media_type: card.media_type
      }
    };
  }

  // ------------------------------------------------------------------
  // API + PIN
  // ------------------------------------------------------------------

  function api(path, payload, token, callback, timeout) {
    var xhr = new XMLHttpRequest();
    var finished = false;

    function done(err, data) {
      if (finished) return;
      finished = true;
      callback(err, data || {});
    }

    xhr.open('POST', API_BASE + path, true);
    xhr.setRequestHeader('Content-Type', 'application/json');
    if (token) xhr.setRequestHeader('Authorization', 'Bearer ' + token);
    xhr.timeout = timeout || 20000;

    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      // Status 0 means the connection dropped or the request was aborted.
      // ontimeout/onerror below report a clearer reason, so ignore it here
      // instead of showing a confusing "HTTP 0".
      if (xhr.status === 0) return;
      var data = {};
      try { data = JSON.parse(xhr.responseText || '{}'); } catch (e) {}
      if (xhr.status >= 200 && xhr.status < 300) done(null, data);
      else done({ status: xhr.status, message: data.error || ('HTTP ' + xhr.status) }, data);
    };
    xhr.ontimeout = function () { done({ status: 0, message: 'timeout' }); };
    xhr.onerror = function () { done({ status: 0, message: 'network' }); };
    xhr.send(JSON.stringify(payload || {}));
  }

  function getApi(path, token, callback, timeout) {
    var xhr = new XMLHttpRequest();
    var finished = false;

    function done(err, data) {
      if (finished) return;
      finished = true;
      callback(err, data || {});
    }

    xhr.open('GET', API_BASE + path, true);
    if (token) xhr.setRequestHeader('Authorization', 'Bearer ' + token);
    xhr.timeout = timeout || 20000;

    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      // Status 0 means the connection dropped or the request was aborted.
      // ontimeout/onerror below report a clearer reason, so ignore it here
      // instead of showing a confusing "HTTP 0".
      if (xhr.status === 0) return;
      var data = {};
      try { data = JSON.parse(xhr.responseText || '{}'); } catch (e) {}
      if (xhr.status >= 200 && xhr.status < 300) done(null, data);
      else done({ status: xhr.status, message: data.error || ('HTTP ' + xhr.status) }, data);
    };
    xhr.ontimeout = function () { done({ status: 0, message: 'timeout' }); };
    xhr.onerror = function () { done({ status: 0, message: 'network' }); };
    xhr.send();
  }

  function getToken() {
    try {
      var token = localStorage.getItem(TOKEN_KEY);
      var expires = Number(localStorage.getItem(TOKEN_EXP_KEY) || 0);
      if (token && expires > Date.now() / 1000) return token;
      localStorage.removeItem(TOKEN_KEY);
      localStorage.removeItem(TOKEN_EXP_KEY);
    } catch (e) {}
    return '';
  }

  function clearToken() {
    try {
      localStorage.removeItem(TOKEN_KEY);
      localStorage.removeItem(TOKEN_EXP_KEY);
    } catch (e) {}
  }

  function saveToken(result) {
    try {
      localStorage.setItem(TOKEN_KEY, result.token);
      localStorage.setItem(TOKEN_EXP_KEY, String(result.expires || (Date.now() / 1000 + 3600)));
    } catch (e) {}
  }

  /**
   * PIN dialog on Lampa's numeric keyboard.  The native text input is hidden
   * by keyboard:'lampa', so the PIN is never shown in clear text; only the
   * masked value (password:true) is rendered.
   */
  var PIN_STYLE_ID = 'media-pin-style';

  /**
   * Lampa's default Input layer is a full-height settings panel.  These rules
   * turn it into a compact centered card with a dimmed backdrop and a classic
   * 3x4 numeric pad, so it does not collide with the player panel.
   */
  function injectPinStyle() {
    if (document.getElementById(PIN_STYLE_ID)) return;
    var style = document.createElement('style');
    style.id = PIN_STYLE_ID;
    style.textContent = [
      '.settings-input.media-pin{position:fixed;inset:0;z-index:120;display:flex;align-items:center;justify-content:center;padding:24px;background:rgba(0,0,0,.78);-webkit-backdrop-filter:blur(2px);backdrop-filter:blur(2px);}',
      '.settings-input.media-pin .settings-input__content{width:min(92vw,440px);height:auto;max-height:92vh;overflow-y:auto;box-sizing:border-box;padding:24px 24px 20px;background:#1b1c1e;border:1px solid rgba(255,255,255,.08);border-radius:20px;box-shadow:0 24px 80px rgba(0,0,0,.65);justify-content:flex-start;}',
      '.settings-input.media-pin .settings-input__title{font-size:1.4em;font-weight:600;line-height:1.25;text-align:center;margin:0 0 4px;}',
      '.settings-input.media-pin .media-pin-subtitle{font-size:.82em;line-height:1.35;color:rgba(255,255,255,.5);text-align:center;margin:0 0 18px;}',
      '.settings-input.media-pin .settings-input__input{display:flex;align-items:center;justify-content:center;height:58px;box-sizing:border-box;margin:0 0 16px;padding:0 12px;font-size:1.9em;font-weight:600;letter-spacing:.38em;color:#fff;background:rgba(255,255,255,.045);border:1px solid rgba(255,255,255,.09);border-radius:12px;}',
      '.settings-input.media-pin .settings-input__input:empty::before{content:"• • • • • •";letter-spacing:.18em;font-size:.62em;color:rgba(255,255,255,.18);}',
      '.settings-input.media-pin .simple-keyboard{display:flex;flex-direction:column;gap:9px;width:100%;}',
      '.settings-input.media-pin .simple-keyboard .hg-row{display:grid;grid-template-columns:repeat(3,1fr);gap:9px;margin:0;}',
      '.settings-input.media-pin .simple-keyboard .hg-button{height:56px;min-width:0;margin:0;padding:0;border-radius:12px;background:rgba(255,255,255,.075);border:1px solid rgba(255,255,255,.07);font-size:1.25em;font-weight:500;transition:background .12s ease,color .12s ease,transform .12s ease;}',
      '.settings-input.media-pin .simple-keyboard .hg-button.focus{background:#fff;color:#151515;border-color:#fff;transform:scale(1.03);}',
      '.settings-input.media-pin .simple-keyboard .hg-button.hg-functionBtn{background:rgba(255,255,255,.045);}',
      '.settings-input.media-pin .simple-keyboard .hg-button.hg-button-ENTER{background:rgba(101,234,167,.16);border-color:rgba(101,234,167,.28);}',
      '.settings-input.media-pin .simple-keyboard .hg-button.hg-button-ENTER.focus{background:#65eaa7;color:#10251a;border-color:#65eaa7;}',
      '.settings-input.media-pin .media-pin-hint{font-size:.75em;line-height:1.4;color:rgba(255,255,255,.35);text-align:center;margin-top:14px;}'
    ].join('');
    document.head.appendChild(style);
  }

  function layoutPinKeypad() {
    var keyboard = document.querySelector('.settings-input.media-pin .simple-keyboard');
    if (!keyboard) return false;
    var buttons = {};
    Array.prototype.forEach.call(keyboard.querySelectorAll('.hg-button'), function (button) {
      buttons[button.getAttribute('data-skbtn')] = button;
    });
    if (!buttons['1'] || !buttons['0'] || !buttons['{ENTER}']) return false;
    if (keyboard.getAttribute('data-media-layout') === '3x4') return true;

    var rows = [
      ['1', '2', '3'],
      ['4', '5', '6'],
      ['7', '8', '9'],
      ['{BKSP}', '0', '{ENTER}']
    ];
    var frag = document.createDocumentFragment();
    rows.forEach(function (codes) {
      var row = document.createElement('div');
      row.className = 'hg-row';
      codes.forEach(function (code) {
        if (buttons[code]) row.appendChild(buttons[code]);
      });
      frag.appendChild(row);
    });
    keyboard.innerHTML = '';
    keyboard.appendChild(frag);
    keyboard.setAttribute('data-media-layout', '3x4');
    return true;
  }

  function decoratePinDialog() {
    var root = document.querySelector('.settings-input');
    if (!root) return false;
    root.classList.add('media-pin');

    // Nothing from the player may overlap the PIN card.
    try {
      if (window.Lampa && Lampa.PlayerPanel && Lampa.PlayerPanel.hide) Lampa.PlayerPanel.hide();
    } catch (e) {}
    try {
      window.jQuery('.media-dl-button.focus').removeClass('focus');
    } catch (e) {}

    var content = root.querySelector('.settings-input__content');
    if (content && !content.querySelector('.media-pin-subtitle')) {
      var subtitle = document.createElement('div');
      subtitle.className = 'media-pin-subtitle';
      subtitle.textContent = 'Введите PIN и нажмите Enter';
      var title = content.querySelector('.settings-input__title');
      if (title && title.parentNode === content) content.insertBefore(subtitle, title.nextSibling);
      else content.insertBefore(subtitle, content.firstChild);
    }

    var laidOut = layoutPinKeypad();
    if (laidOut && content && !content.querySelector('.media-pin-hint')) {
      var hint = document.createElement('div');
      hint.className = 'media-pin-hint';
      hint.textContent = 'Цифры/Enter с клавиатуры · Стрелки — выбор · Back — отмена';
      content.appendChild(hint);
    }

    // Rebuild the controller collection after moving the buttons and start
    // from the center key (5), which is one step away from every digit.
    if (laidOut) {
      try {
        var key5 = root.querySelector('.simple-keyboard [data-skbtn="5"]');
        if (key5) {
          Lampa.Controller.collectionSet(window.jQuery('.simple-keyboard'));
          Lampa.Controller.collectionFocus(key5, window.jQuery('.simple-keyboard'));
        }
      } catch (e) {}
    }
    return true;
  }

  function openPinDecorator() {
    injectPinStyle();
    var tries = 0;
    (function wait() {
      if (decoratePinDialog()) return;
      if (tries++ < 30) setTimeout(wait, 50);
    })();
  }

  function controllerName() {
    try {
      var current = window.Lampa && Lampa.Controller && Lampa.Controller.enabled && Lampa.Controller.enabled();
      return (current && current.name) || '';
    } catch (e) {
      return '';
    }
  }

  /**
   * Lampa's on-screen keyboard unregisters its DOM a moment before the
   * controller is switched back.  If a Select opened from the keyboard closes
   * in that window, Controller.toggle('keybord') calls collectionSet(undefined)
   * and the whole UI crashes.  Ignore empty containers instead of throwing.
   */
  function patchController() {
    if (!window.Lampa || !Lampa.Controller || Lampa.Controller.__mediaPatched) return;
    var collectionSet = Lampa.Controller.collectionSet;
    var collectionFocus = Lampa.Controller.collectionFocus;

    Lampa.Controller.collectionSet = function (html) {
      var element = html && html instanceof window.jQuery ? html[0] : html;
      if (!element || typeof element.querySelectorAll !== 'function') return;
      return collectionSet.apply(this, arguments);
    };

    Lampa.Controller.collectionFocus = function (target, html) {
      var element = html && html instanceof window.jQuery ? html[0] : html;
      if (!element || typeof element.querySelectorAll !== 'function') {
        var focusable = target && target instanceof window.jQuery ? target[0] : target;
        if (focusable) {
          try { Lampa.Controller.focus(focusable); } catch (e) {}
        }
        return;
      }
      return collectionFocus.apply(this, arguments);
    };

    Lampa.Controller.__mediaPatched = true;
  }

  /**
   * After the PIN dialog closes, make sure Lampa is not left on the dead
   * 'keybord' controller (its DOM is already gone, so the next Back would
   * throw).  Return to the screen that opened the dialog.
   */
  function restoreController(name) {
    setTimeout(function () {
      try {
        if (!window.Lampa || !Lampa.Controller) return;
        if (controllerName() !== 'keybord') return;
        var target = name && name !== 'keybord' ? name : 'content';
        Lampa.Controller.toggle(target);
        setTimeout(function () {
          if (controllerName() !== 'keybord') return;
          try { Lampa.Controller.toggle('content'); } catch (e) {}
        }, 80);
      } catch (e) {}
    }, 80);
  }

  function promptPin(callback, cancel) {
    var before = controllerName();
    if (!(window.Lampa && Lampa.Input && Lampa.Input.edit)) {
      var value = window.prompt('PIN для скачивания');
      if (value) callback(String(value).trim());
      else if (cancel) cancel();
      return;
    }

    // Close the player panel before the PIN layer opens so it cannot show
    // through or steal focus.
    try {
      if (Lampa.PlayerPanel && Lampa.PlayerPanel.hide) Lampa.PlayerPanel.hide();
    } catch (e) {}

    var cancelled = false;
    var typed = '';
    var cleanup = function () {};
    var keyboard = Lampa.Input.edit(
      {
        title: 'PIN для скачивания',
        value: '',
        nosave: true,
        password: true,
        keyboard: 'lampa',
        layout: 'nums',
        nomic: true
      },
      function (value) {
        cleanup();
        restoreController(before);
        value = String(value || '').trim();
        if (!cancelled && value) callback(value);
        else if (cancel) cancel();
      }
    );
    openPinDecorator();
    if (!keyboard) return;

    /**
     * Physical keyboard support for Lampa desktop.  The on-screen pad keeps
     * working, but digits, Backspace, Enter and Escape are handled directly.
     * The capture listener on window runs before Lampa's Keypad, so Enter
     * submits the PIN instead of activating the focused pad button.
     */
    var onKeyDown = function (event) {
      if (event.ctrlKey || event.metaKey || event.altKey) return;
      var key = event.key || '';
      if (/^[0-9]$/.test(key)) {
        event.preventDefault();
        event.stopPropagation();
        typed += key;
        keyboard.value(typed);
      } else if (key === 'Backspace') {
        event.preventDefault();
        event.stopPropagation();
        typed = typed.slice(0, -1);
        keyboard.value(typed);
      } else if (key === 'Enter' || key === 'NumpadEnter') {
        event.preventDefault();
        event.stopPropagation();
        keyboard.listener.send('enter');
      } else if (key === 'Escape') {
        event.preventDefault();
        event.stopPropagation();
        cancelled = true;
        keyboard.listener.send('back');
      }
    };
    var onKeyUp = function (event) {
      var key = event.key || '';
      if (key === 'Enter' || key === 'NumpadEnter') {
        event.preventDefault();
        event.stopPropagation();
      }
    };

    // Touch devices already type into the native input; only intercept
    // physical keys where Lampa draws its own numeric pad.
    var mobile = false;
    try {
      mobile = Boolean(Lampa.Platform && Lampa.Platform.screen && Lampa.Platform.screen('mobile'));
    } catch (e) {}
    if (!mobile) {
      window.addEventListener('keydown', onKeyDown, true);
      window.addEventListener('keyup', onKeyUp, true);
      cleanup = function () {
        window.removeEventListener('keydown', onKeyDown, true);
        window.removeEventListener('keyup', onKeyUp, true);
        cleanup = function () {};
      };
    }
  }

  function formatWait(seconds) {
    seconds = Math.max(0, Math.ceil(Number(seconds) || 0));
    if (seconds >= 3600) {
      var hours = Math.floor(seconds / 3600);
      var minutes = Math.round((seconds % 3600) / 60);
      return hours + ' ч' + (minutes ? ' ' + minutes + ' мин' : '');
    }
    if (seconds >= 60) return Math.ceil(seconds / 60) + ' мин';
    return seconds + ' сек';
  }

  function authErrorText(err, data) {
    data = data || {};
    if (!err) return 'Неверный PIN для скачивания';
    if (err.status === 429) {
      return 'Слишком много попыток. Повторите через ' + formatWait(data.retry_after || 300);
    }
    if (err.status === 0) return 'Сервер скачивания недоступен';
    if (err.status === 403) {
      if (typeof data.attempts_left === 'number' && data.attempts_left > 0) {
        return 'Неверный PIN. Осталось попыток: ' + data.attempts_left;
      }
      return 'Неверный PIN для скачивания';
    }
    return 'Ошибка проверки PIN: ' + (err.message || 'сервер недоступен');
  }

  function ensureAuth(callback) {
    var token = getToken();
    if (token) return callback(token);
    if (state.authing) return;

    state.authing = true;
    var attempt = 0;

    function ask() {
      promptPin(
        function (pin) {
          api('/auth', { pin: pin }, '', function (err, result) {
            if (err || !result.token) {
              attempt++;
              var left = result && typeof result.attempts_left === 'number' ? result.attempts_left : null;
              var retry = err && err.status === 403 && (left === null || left > 0);
              if (retry && attempt < PIN_TRIES) {
                toast(left !== null ? 'Неверный PIN. Осталось попыток: ' + left : 'Неверный PIN. Попробуйте ещё раз', 2500);
                setTimeout(ask, 350);
              } else {
                state.authing = false;
                toast(authErrorText(err, result), 5000);
              }
              return;
            }
            state.authing = false;
            saveToken(result);
            callback(result.token);
          });
        },
        function () {
          state.authing = false;
        }
      );
    }

    ask();
  }

  // ------------------------------------------------------------------
  // whole-series download
  // ------------------------------------------------------------------

  function totalSeasons(card) {
    if (!card) return null;
    var count = parseInt(card.number_of_seasons || 0, 10);
    if (count > 0) return count;
    if (card.seasons && card.seasons.length) {
      var max = 0;
      for (var i = 0; i < card.seasons.length; i++) {
        var number = parseInt(card.seasons[i] && card.seasons[i].season_number, 10) || 0;
        if (number > max) max = number;
      }
      if (max > 0) return max;
    }
    return null;
  }

  function parserCard(card) {
    var movie = {};
    card = card || {};
    for (var key in card) {
      if (Object.prototype.hasOwnProperty.call(card, key)) movie[key] = card[key];
    }
    if (!Array.isArray(movie.genres)) movie.genres = [];
    movie.title = movie.title || movie.name || '';
    movie.original_title = movie.original_title || movie.original_name || '';
    movie.number_of_seasons = parseInt(movie.number_of_seasons || 0, 10) || 0;
    return movie;
  }

  function seriesPackQueries(card) {
    var queries = [];

    function add(value) {
      value = String(value || '').replace(/\s+/g, ' ').trim();
      if (!value) return;
      var key = value.toLowerCase();
      for (var i = 0; i < queries.length; i++) {
        if (queries[i].toLowerCase() === key) return;
      }
      queries.push(value);
    }

    var localized = card.title || card.name || '';
    var original = card.original_title || card.original_name || '';
    var year = String(card.first_air_date || card.release_date || '').slice(0, 4);

    add(localized);
    if (original && original.toLowerCase() !== localized.toLowerCase()) add(original);
    add(localized + ' все сезоны');
    add(original + ' complete series');
    add(localized + ' полный сериал');
    add(original + ' all seasons');
    if (year) add(localized + ' ' + year);
    return queries.slice(0, 6);
  }

  function seasonPackQueries(card, season) {
    var queries = [];
    var number = parseInt(season, 10) || 1;

    function add(value) {
      value = String(value || '').replace(/\s+/g, ' ').trim();
      if (!value) return;
      var key = value.toLowerCase();
      for (var i = 0; i < queries.length; i++) {
        if (queries[i].toLowerCase() === key) return;
      }
      queries.push(value);
    }

    var localized = card.title || card.name || '';
    var original = card.original_title || card.original_name || '';
    var year = String(card.first_air_date || card.release_date || '').slice(0, 4);

    add(localized + ' ' + number + ' сезон');
    add(localized + ' сезон ' + number);
    add(localized + ' S' + pad(number));
    if (original && original.toLowerCase() !== localized.toLowerCase()) {
      add(original + ' season ' + number);
      add(original + ' S' + pad(number));
    }
    if (year) add(localized + ' ' + year + ' ' + number + ' сезон');
    return queries.slice(0, 6);
  }

  function packSeasons(pack, total) {
    var seasons = [];
    if (!pack) return seasons;

    var from = pack.season === null || pack.season === undefined
      ? null : parseInt(pack.season, 10);
    var to = pack.seasonTo === null || pack.seasonTo === undefined
      ? from : parseInt(pack.seasonTo, 10);
    if (from === null || isNaN(from)) {
      // "E01-E13" without a season only makes sense for a one-season show.
      if (total === 1) seasons.push(1);
      return seasons;
    }
    if (to === null || isNaN(to) || to < from) to = from;

    var episodeCount = pack.to === null || pack.to === undefined
      ? null : parseInt(pack.to, 10);
    if (to >= 100) {
      to = total || 50;
    } else if (pack.full && episodeCount !== null && episodeCount >= 50 && to <= 1) {
      // "S1E1-151 of 151" is a whole show listed as one long season.
      to = total || Math.min(episodeCount, 50);
    }
    if (total) to = Math.min(to, total);

    for (var season = Math.max(1, from); season <= to; season++) seasons.push(season);
    return seasons;
  }

  function seriesPackCandidate(element, card, total) {
    var raw = String(element && element.Title || '');
    if (!raw) return null;
    var text = normalizeText(raw);

    // The same junk filters as normal playback: a CAM rip, audiobook or
    // soundtrack must never be selected for a whole-series download.
    if (/\b(cam|hdcam|camrip|hdts|telesync|telecine|scr|screener)\b/.test(text)) return null;
    if (/\b(mp3|flac|lossless|audiobook|fb2|pdf|epub|djvu|soundtrack|ost)\b/.test(text) ||
        /(?:аудиокниг|дискографи|саундтрек)/i.test(raw)) return null;
    if (/\b(sample|trailer|teaser|featurette|interview|bonus|extras?)\b/.test(text)) return null;

    var relevance = relevanceScore(element, card);
    if (relevance < 0.55) return null;

    var pack = torrentPackInfo(raw);
    if (!pack) return null;
    var seasons = packSeasons(pack, total);
    if (!seasons.length) return null;

    var episodeCount = pack.to === null || pack.to === undefined
      ? null : parseInt(pack.to, 10);
    var explicitAll = /(?:все\s+сезоны|полный\s+сериал|весь\s+сериал|complete\s+(?:series|collection)|all\s+seasons)/i.test(raw);
    var coversAll = false;
    if (total) {
      coversAll = seasons.length >= total &&
        seasons[0] === 1 && seasons[seasons.length - 1] >= total;
    } else {
      coversAll = explicitAll ||
        (pack.seasonTo !== null && pack.seasonTo !== undefined && parseInt(pack.seasonTo, 10) >= 50) ||
        ((pack.seasonTo === null || pack.seasonTo === undefined || parseInt(pack.seasonTo, 10) <= 1) &&
         episodeCount !== null && episodeCount >= 50);
    }

    var seeds = parseInt(element.Seeders || 0, 10) || 0;
    var tracker = String(element.Tracker || '').trim();
    var prefs = autoplayPrefsFor(card);
    var score = relevance * 120;
    if (exactTitleMatch(element, card)) score += 35;
    if (explicitAll) score += 30;
    if (seasons.length > 1) score += Math.min(30, seasons.length * 4);
    if (coversAll) score += 90;
    if (prefs.audio !== 'any' && releaseAudioMatches(raw, card, prefs.audio)) score += 22;
    if (isRussianOrigin(card)) score += 8;
    // Use the saved autoplay quality instead of a fixed 1080p bias: a 4K
    // preference must be able to pick a 4K season pack.  A per-series
    // override wins over the global choice.
    score += qualityPreferenceScore(text, prefs.quality);
    if (/bdremux|bluray|web-?dl|bdrip|hdtv|dvdrip/i.test(text)) score += 5;
    if (/\b3d\b/i.test(text)) score -= 30;
    score += Math.min(28, Math.log(seeds + 1) * 7);
    if (seeds === 0) score -= 25;

    // Stay on the tracker the user is browsing.  A release opened from
    // one indexer must not silently turn into a download from another just
    // because the other pack scored a little higher.  An identical torrent
    // (the opened release itself) wins outright; otherwise the same tracker
    // is preferred over every other indexer.
    var current = preferredTorrentElement();
    var currentTracker = String((current && current.Tracker) || state.preferredTracker || '').trim();
    var currentSource = torrentSource(current) || String(state.preferredSource || '').trim();
    var currentTitle = current ? normalizeText(current.Title) : '';
    var sameSource = Boolean(currentSource) && torrentSource(element) === currentSource;
    // Jackett download links change between searches, so the exact opened
    // release is also recognised by its normalised title.
    var sameRelease = Boolean(currentTitle) && normalizeText(raw) === currentTitle;
    var sameTracker = Boolean(currentTracker) && tracker &&
      tracker.toLowerCase() === currentTracker.toLowerCase();
    if (sameSource || sameRelease) score += 220;
    else if (sameTracker) score += 90;

    return {
      element: element,
      pack: pack,
      seasons: seasons,
      coversAll: coversAll,
      seeds: seeds,
      tracker: tracker,
      sameSource: sameSource,
      sameRelease: sameRelease,
      sameTracker: sameTracker,
      score: score
    };
  }

  function seasonRanges(seasons) {
    seasons = (seasons || []).slice().sort(function (a, b) { return a - b; });
    if (!seasons.length) return '';
    if (seasons.length > 20) return 'все сезоны';
    var parts = [];
    var start = seasons[0];
    var previous = seasons[0];
    for (var i = 1; i <= seasons.length; i++) {
      var current = seasons[i];
      if (current === previous + 1) {
        previous = current;
        continue;
      }
      parts.push(start === previous ? String(start) : start + '-' + previous);
      start = previous = current;
    }
    return parts.join(', ');
  }

  function formatSize(bytes) {
    bytes = Number(bytes) || 0;
    if (bytes >= 1000 * 1000 * 1000 * 1000) return (bytes / (1000 * 1000 * 1000 * 1000)).toFixed(2) + ' ТБ';
    if (bytes >= 1000 * 1000 * 1000) return (bytes / (1000 * 1000 * 1000)).toFixed(1) + ' ГБ';
    if (bytes >= 1000 * 1000) return Math.round(bytes / (1000 * 1000)) + ' МБ';
    return '';
  }

  function plural(count, one, few, many) {
    count = Math.abs(count) % 100;
    var last = count % 10;
    if (count > 10 && count < 20) return many;
    if (last === 1) return one;
    if (last >= 2 && last <= 4) return few;
    return many;
  }

  // Candidates found on the tracker the user is currently browsing.  Used to
  // keep a session from silently switching to a release from another indexer.
  function currentTrackerPool(list) {
    var preferred = [];
    var seen = {};
    for (var i = 0; i < list.length; i++) {
      // A tracker match is broader than an exact-source match: when the user
      // opened one season pack, the other seasons from the same tracker are
      // what make a complete plan possible.  The exact opened release must
      // stay in the same pool, otherwise it is dropped in favour of a
      // different (higher-scoring) release from that tracker.
      if (!(list[i].sameSource || list[i].sameRelease || list[i].sameTracker)) continue;
      var key = normalizeText(list[i].element.Title) + '|' + String(list[i].element.Size || '');
      if (seen[key]) continue;
      seen[key] = true;
      preferred.push(list[i]);
    }
    return preferred;
  }

  function buildSeriesPlan(candidates, total) {
    var list = (candidates || []).slice().sort(function (a, b) {
      return b.score - a.score;
    });
    if (!list.length) return null;

    // Cards from some sources do not expose number_of_seasons.  Infer it
    // from the best releases so a set of season packs still forms a plan.
    if (!total) {
      var max = 0;
      for (var i = 0; i < list.length; i++) {
        if (list[i].seasons.length) {
          max = Math.max(max, list[i].seasons[list[i].seasons.length - 1]);
        }
      }
      total = max || null;
    }
    if (!total) return null;

    for (var j = 0; j < list.length; j++) {
      var covers = true;
      for (var wanted = 1; wanted <= total; wanted++) {
        if (list[j].seasons.indexOf(wanted) < 0) {
          covers = false;
          break;
        }
      }
      list[j].coversAll = covers;
    }

    // If the current tracker can supply every season on its own, plan only
    // from it.  This is what stops a session from offering a release from
    // another indexer.  When it cannot cover the show, fall back to all
    // indexers so a mixed plan is still possible.
    var preferred = currentTrackerPool(list);
    if (preferred.length) {
      var coveredByPreferred = {};
      for (var p = 0; p < preferred.length; p++) {
        for (var ps = 0; ps < preferred[p].seasons.length; ps++) {
          coveredByPreferred[preferred[p].seasons[ps]] = true;
        }
      }
      var preferredComplete = true;
      for (var check = 1; check <= total; check++) {
        if (!coveredByPreferred[check]) {
          preferredComplete = false;
          break;
        }
      }
      if (preferredComplete) list = preferred;
    }

    var whole = null;
    for (var k = 0; k < list.length; k++) {
      if (list[k].coversAll) {
        whole = list[k];
        break;
      }
    }
    if (whole) {
      return { mode: 'single', items: [whole], seasons: whole.seasons.slice(), total: total, missing: [] };
    }

    var uncovered = {};
    for (var season = 1; season <= total; season++) uncovered[season] = true;
    var chosen = [];
    var used = {};

    while (true) {
      var best = null;
      var bestValue = -Infinity;
      for (var c = 0; c < list.length; c++) {
        var candidate = list[c];
        var key = normalizeText(candidate.element.Title) + '|' + String(candidate.element.Size || '');
        if (used[key]) continue;
        var gain = 0;
        for (var s = 0; s < candidate.seasons.length; s++) {
          if (uncovered[candidate.seasons[s]]) gain++;
        }
        if (!gain) continue;
        var value = candidate.score + gain * 80;
        if (value > bestValue) {
          bestValue = value;
          best = { candidate: candidate, key: key };
        }
      }
      if (!best) break;
      used[best.key] = true;
      chosen.push(best.candidate);
      for (var n = 0; n < best.candidate.seasons.length; n++) {
        uncovered[best.candidate.seasons[n]] = false;
      }
    }

    if (!chosen.length) return null;
    var covered = [];
    var missing = [];
    for (var value = 1; value <= total; value++) {
      if (uncovered[value]) missing.push(value);
      else covered.push(value);
    }
    return {
      mode: missing.length ? 'partial' : 'seasons',
      items: chosen,
      seasons: covered,
      total: total,
      missing: missing
    };
  }

  function collectPacks(card, queries, total, onDone) {
    var candidates = [];
    var seen = {};
    var finished = false;
    var timer = null;

    function candidateKey(element) {
      var source = torrentSource(element);
      var hash = source.match(/btih:([a-z0-9]+)/i);
      if (hash) return 'h:' + hash[1].toLowerCase();
      return 't:' + normalizeText(element.Title) + '|' + String(element.Size || element.size || '');
    }

    function addElement(element) {
      if (finished || !element) return;
      var key = candidateKey(element);
      if (!key || seen[key]) return;
      var candidate = seriesPackCandidate(element, card, total);
      if (!candidate) return;
      seen[key] = true;
      candidates.push(candidate);
    }

    function hasWhole() {
      var wantTracker = preferredTrackerName().toLowerCase();
      var wantSource = preferredTorrentSource();
      for (var i = 0; i < candidates.length; i++) {
        if (!candidates[i].coversAll) continue;
        // With no preferred release there is nothing to wait for.  Otherwise
        // keep searching until the current tracker's own pack is found, so a
        // fast answer from one indexer cannot end the search before the
        // opened indexer is seen.
        if (!wantTracker && !wantSource) return true;
        if (candidates[i].sameRelease) return true;
        if (wantSource && candidates[i].sameSource) return true;
        if (wantTracker && candidates[i].sameTracker) return true;
      }
      return false;
    }

    function finish() {
      if (finished) return;
      if (timer) clearTimeout(timer);
      // The opened release may not be in the parser's result page (tracker
      // lists are sorted/paged).  Add it before marking the search finished,
      // otherwise addElement rejects it and the plan can silently fall back
      // to a different tracker.
      addElement(preferredTorrentElement());
      finished = true;
      onDone(candidates, total);
    }

    function runBatch(list, offset, done) {
      if (!list.length) return done();
      var pending = list.length;
      var settled = false;

      function settle() {
        if (settled) return;
        pending--;
        if (pending <= 0) {
          settled = true;
          done();
        }
      }

      for (var i = 0; i < list.length; i++) {
        (function (index, query) {
          try {
            Lampa.Parser.get(
              { movie: parserCard(card), search: query, __mediaNoExpand: true },
              function (data) {
                var items = (data && data.Results) || [];
                var merged = mergeTorrentResults([items]);
                for (var j = 0; j < merged.length; j++) addElement(merged[j]);
                settle();
              },
              function () { settle(); }
            );
          } catch (e) {
            settle();
          }
        })(i, list[i]);
      }
    }

    // The search is useful even when a tracker answers slowly, so return the
    // best packs found after 45 seconds instead of hanging the player UI.
    timer = setTimeout(finish, 45000);

    if (!queries.length) {
      finish();
      return;
    }
    runBatch(queries.slice(0, 2), 0, function () {
      if (finished) return;
      if (hasWhole()) return finish();
      runBatch(queries.slice(2, 4), 2, function () {
        if (finished) return;
        if (hasWhole()) return finish();
        runBatch(queries.slice(4, 6), 4, finish);
      });
    });
  }

  function collectSeriesPacks(card, onDone) {
    collectPacks(card, seriesPackQueries(card), totalSeasons(card), onDone);
  }

  function collectSeasonPacks(card, season, onDone) {
    var number = parseInt(season, 10) || 1;
    collectPacks(card, seasonPackQueries(card, number), totalSeasons(card), function (candidates, total) {
      var filtered = [];
      for (var i = 0; i < candidates.length; i++) {
        if (candidates[i].seasons.indexOf(number) !== -1) filtered.push(candidates[i]);
      }
      onDone(filtered, total);
    });
  }

  function showSeriesPlan(plan, onConfirm) {
    if (!window.Lampa || !Lampa.Select || !Lampa.Select.show) return onConfirm(plan);

    var items = [];
    var title;
    var subtitle;
    if (plan.mode === 'single') {
      var candidate = plan.items[0];
      title = 'Весь сериал' + (plan.total ? ' · ' + seasonRanges(plan.seasons) : '');
      subtitle = [
        candidate.element.size || formatSize(candidate.element.Size),
        candidate.seeds + ' ' + plural(candidate.seeds, 'сид', 'сида', 'сидов'),
        String(candidate.element.Tracker || '')
      ].filter(Boolean).join(' · ');
    } else {
      title = 'Скачать ' + plan.items.length + ' ' +
        plural(plan.items.length, 'раздачу', 'раздачи', 'раздач');
      subtitle = 'Сезоны ' + seasonRanges(plan.seasons);
      if (plan.missing.length) subtitle += ' · не найдены: ' + seasonRanges(plan.missing);
      var trackers = [];
      for (var ti = 0; ti < plan.items.length; ti++) {
        var trackerName = plan.items[ti].tracker || String(plan.items[ti].element.Tracker || '');
        if (trackerName && trackers.indexOf(trackerName) < 0) trackers.push(trackerName);
      }
      if (trackers.length) subtitle += ' · ' + trackers.join(', ');
    }

    items.push({ title: title, subtitle: subtitle, action: 'download' });
    items.push({ title: 'Отмена', action: 'cancel' });
    Lampa.Select.show({
      title: plan.mode === 'single' ? 'Скачать весь сериал' : 'Скачать сериал',
      items: items,
      onSelect: function (item) {
        if (item.action === 'download') onConfirm(plan);
      },
      onBack: function () {}
    });
  }

  function sendDownloads(payloads, successText, retry) {
    if (!payloads || !payloads.length) return;
    ensureAuth(function (token) {
      state.downloading = true;
      var index = 0;
      var added = 0;
      var failed = 0;

      function next() {
        if (index >= payloads.length) {
          state.downloading = false;
          if (failed) {
            toast('Добавлено ' + added + ' из ' + payloads.length + ' раздач', 7000);
          } else {
            toast(successText, 7000);
          }
          return;
        }
        var payload = payloads[index++];
        api('/download', payload, token, function (err) {
          if (err && err.status === 401 && !retry) {
            state.downloading = false;
            clearToken();
            return sendDownloads(payloads, successText, true);
          }
          if (err) {
            failed++;
            toast('Ошибка скачивания: ' + (err.message || 'сервер недоступен'), 6000);
            return setTimeout(next, 300);
          }
          added++;
          if (index < payloads.length) setTimeout(next, 250);
          else next();
        });
      }

      next();
    });
  }

  function startSeriesDownload(payload, card, fromCard) {
    if (state.searchingPacks || state.downloading) return;
    state.searchingPacks = true;
    toast('Ищу полный сериал…', 4000);
    collectSeriesPacks(card, function (candidates, total) {
      state.searchingPacks = false;
      var plan = buildSeriesPlan(candidates, total);
      if (!plan) {
        toast(fromCard
          ? 'Полный сериал не найден. Выберите сезон в меню «Скачать».'
          : 'Полный сериал не найден. Можно скачать текущую серию.', 7000);
        return;
      }
      showSeriesPlan(plan, function (chosen) {
        var payloads = [];
        for (var i = 0; i < chosen.items.length; i++) {
          var candidate = chosen.items[i];
          var item = {};
          for (var key in payload) {
            if (Object.prototype.hasOwnProperty.call(payload, key)) item[key] = payload[key];
          }
          item.magnet = torrentSource(candidate.element);
          item.title = candidate.element.Title || payload.title;
          item.file = '';
          item.season = candidate.seasons.length === 1 ? candidate.seasons[0] : null;
          item.episode = null;
          item.scope = 'series';
          payloads.push(item);
        }
        var name = (payload.card && (payload.card.name || payload.card.title)) || payload.title;
        var text = chosen.mode === 'single'
          ? 'Скачиваю сериал: ' + shortText(name, 46) + ' (' + seasonRanges(chosen.seasons) + ')'
          : 'Скачиваю сериал: ' + shortText(name, 40) + ' · ' +
            chosen.items.length + ' ' + plural(chosen.items.length, 'раздача', 'раздачи', 'раздач');
        sendDownloads(payloads, text);
      });
    });
  }

  function buildSeasonPlan(candidates, season) {
    var number = parseInt(season, 10) || 1;
    var list = (candidates || []).slice();
    // Prefer the tracker the user is browsing.  Only fall back to other
    // trackers when the current one has no pack for this season.
    var preferred = currentTrackerPool(list);
    if (preferred.length) list = preferred;
    list.sort(function (a, b) {
      var scoreA = a.score + (a.seasons.length === 1 ? 60 : 0) - (a.seasons.length > 3 ? 25 : 0);
      var scoreB = b.score + (b.seasons.length === 1 ? 60 : 0) - (b.seasons.length > 3 ? 25 : 0);
      return scoreB - scoreA;
    });
    if (!list.length) return null;
    return { mode: 'season', season: number, items: [list[0]] };
  }

  function showSeasonPlan(plan, onConfirm) {
    if (!window.Lampa || !Lampa.Select || !Lampa.Select.show) return onConfirm(plan);

    var candidate = plan.items[0];
    var subtitle = [
      candidate.element.size || formatSize(candidate.element.Size),
      candidate.seeds + ' ' + plural(candidate.seeds, 'сид', 'сида', 'сидов'),
      String(candidate.element.Tracker || '')
    ].filter(Boolean).join(' · ');

    Lampa.Select.show({
      title: 'Скачать сезон ' + plan.season,
      items: [
        {
          title: 'Сезон ' + plan.season,
          subtitle: subtitle,
          action: 'download'
        },
        { title: 'Отмена', action: 'cancel' }
      ],
      onSelect: function (item) {
        if (item.action === 'download') onConfirm(plan);
      },
      onBack: function () {}
    });
  }

  function startSeasonDownload(payload, card, season, fromCard) {
    var number = parseInt(season, 10) || 1;
    if (state.searchingPacks || state.downloading) return;
    state.searchingPacks = true;
    toast('Ищу сезон ' + number + '…', 4000);
    collectSeasonPacks(card, number, function (candidates) {
      state.searchingPacks = false;
      var plan = buildSeasonPlan(candidates, number);
      if (!plan) {
        toast(fromCard
          ? 'Пакет сезона ' + number + ' не найден. Попробуйте другой сезон.'
          : 'Пакет сезона ' + number + ' не найден. Можно скачать текущую серию.', 7000);
        return;
      }
      showSeasonPlan(plan, function (chosen) {
        var candidate = chosen.items[0];
        var item = {};
        for (var key in payload) {
          if (Object.prototype.hasOwnProperty.call(payload, key)) item[key] = payload[key];
        }
        item.magnet = torrentSource(candidate.element);
        item.title = candidate.element.Title || payload.title;
        item.file = '';
        item.season = chosen.season;
        item.episode = null;
        item.scope = 'season';
        var name = (payload.card && (payload.card.name || payload.card.title)) || payload.title;
        sendDownloads(
          [item],
          'Скачиваю сезон ' + chosen.season + ': ' + shortText(name, 42)
        );
      });
    });
  }

  function showDownloadMenu(payload, card) {
    var season = payload.season;
    var episode = payload.episode;
    var seasonNumber = parseInt(season, 10) || 0;
    var label = '';
    if (season !== undefined && season !== null) {
      label = 'S' + pad(season);
      if (episode !== undefined && episode !== null) label += 'E' + pad(episode);
    } else if (episode !== undefined && episode !== null) {
      label = 'Серия ' + episode;
    }

    var total = totalSeasons(card);
    var items = [
      {
        title: 'Весь сериал',
        subtitle: total ? 'Все сезоны (' + total + ')' : 'Найти полный пакет сезонов',
        action: 'series'
      }
    ];
    if (seasonNumber > 0) {
      items.push({
        title: 'Весь сезон ' + seasonNumber,
        subtitle: 'Все серии сезона ' + seasonNumber,
        action: 'season'
      });
    }
    items.push({
      title: 'Текущую серию',
      subtitle: (label ? label + ' · ' : '') + 'Только эта серия',
      action: 'episode'
    });

    Lampa.Select.show({
      title: 'Скачать',
      items: items,
      onSelect: function (item) {
        if (item.action === 'series') {
          startSeriesDownload(payload, card);
          return;
        }
        if (item.action === 'season') {
          startSeasonDownload(payload, card, seasonNumber);
          return;
        }
        var episodePayload = {};
        for (var key in payload) {
          if (Object.prototype.hasOwnProperty.call(payload, key)) episodePayload[key] = payload[key];
        }
        episodePayload.scope = 'episode';
        var name = (episodePayload.card && (episodePayload.card.name || episodePayload.card.title)) || episodePayload.title;
        sendDownloads(
          [episodePayload],
          'Скачиваю серию: ' + shortText(name, 46) + (label ? ' · ' + label : '')
        );
      },
      onBack: function () {}
    });
  }

  function requestDownload() {
    if (state.downloading || state.authing || state.searchingPacks) return;
    var payload = buildPayload();
    if (!payload) {
      toast('Не удалось определить текущую раздачу', 5000);
      return;
    }

    var card = richerCard(state.fullCard, richerCard(state.card, payload.card)) || {};
    if (!isSeries(card)) {
      payload.scope = 'movie';
      var movieName = (payload.card && (payload.card.title || payload.card.name)) || payload.title;
      sendDownloads([payload], 'Скачиваю фильм: ' + shortText(movieName, 52));
      return;
    }
    if (!window.Lampa || !Lampa.Select || !Lampa.Select.show) {
      payload.scope = 'episode';
      sendDownloads([payload], 'Скачиваю серию: ' + shortText(payload.title, 48));
      return;
    }
    showDownloadMenu(payload, card);
  }

  // ------------------------------------------------------------------
  // download straight from a movie/series card
  // ------------------------------------------------------------------

  // A card opened from the catalogue has no selected release, so the player's
  // buildPayload() cannot be used there.  This payload carries the identity
  // and the search replaces magnet/title with the chosen release.
  function cardDownloadPayload(card) {
    card = card || {};
    return {
      magnet: '',
      title: card.title || card.name || '',
      file: '',
      season: null,
      episode: null,
      card: {
        id: card.id,
        source: card.source,
        imdb_id: card.imdb_id,
        title: card.title,
        name: card.name,
        original_title: card.original_title,
        original_name: card.original_name,
        release_date: card.release_date,
        first_air_date: card.first_air_date,
        number_of_seasons: card.number_of_seasons,
        original_language: card.original_language,
        origin_country: card.origin_country,
        media_type: card.media_type
      }
    };
  }

  function downloadSearchQueries(card) {
    var queries = [];
    function add(value) {
      value = String(value || '').replace(/\s+/g, ' ').trim();
      if (!value) return;
      var key = value.toLowerCase();
      for (var i = 0; i < queries.length; i++) {
        if (queries[i].toLowerCase() === key) return;
      }
      queries.push(value);
    }
    var title = card.title || card.name || '';
    var original = card.original_title || card.original_name || '';
    var year = String(card.release_date || card.first_air_date || '').slice(0, 4);
    add(title);
    if (original && original.toLowerCase() !== String(title).toLowerCase()) add(original);
    if (year) {
      if (title) add(title + ' ' + year);
      if (original) add(original + ' ' + year);
    }
    return queries.slice(0, 4);
  }

  // The same junk filter used for pack searches.  scoreTorrent() penalises
  // these, but a well-seeded audiobook can still out-score a real release in
  // a standalone search, so they are excluded outright here.
  function downloadJunkRelease(element) {
    var raw = String(element && element.Title || '');
    var text = normalizeText(raw);
    if (/\b(cam|hdcam|camrip|hdts|telesync|telecine|scr|screener)\b/.test(text)) return true;
    if (/\b(mp3|flac|lossless|audiobook|fb2|pdf|epub|djvu|soundtrack|ost)\b/.test(text) ||
        /(?:аудиокниг|дискографи|саундтрек)/i.test(raw)) return true;
    if (/\b(sample|trailer|teaser|featurette|interview|bonus|extras?)\b/.test(text)) return true;
    return false;
  }

  // Search the configured indexers for one movie and return the release the
  // same scoring would pick for autoplay.  Whole-series/season downloads
  // already have their own pack search; this is only for a single movie.
  function findMovieDownloadRelease(card, done) {
    var queries = downloadSearchQueries(card);
    if (!queries.length) {
      done(null);
      return;
    }
    var groups = [];
    var pending = queries.length;
    var finished = false;
    var timer = null;

    function finish() {
      if (finished) return;
      finished = true;
      if (timer) clearTimeout(timer);
      var merged = mergeTorrentResults(groups);
      var best = null;
      var bestScore = -Infinity;
      for (var i = 0; i < merged.length; i++) {
        var element = merged[i] || {};
        if (!torrentSource(element)) continue;
        if (downloadJunkRelease(element)) continue;
        if (relevanceScore(element, card) < 0.55) continue;
        // CAM/TS, samples, audiobooks and soundtracks score far below zero.
        var score = scoreTorrent({ element: element }, card, null);
        if (score <= -150) continue;
        if (score > bestScore) {
          bestScore = score;
          best = element;
        }
      }
      done(best);
    }

    function settle() {
      pending--;
      if (pending <= 0) finish();
    }

    for (var i = 0; i < queries.length; i++) {
      (function (query) {
        try {
          Lampa.Parser.get(
            { movie: parserCard(card), search: query, __mediaNoExpand: true },
            function (data) {
              groups.push((data && data.Results) || []);
              settle();
            },
            settle
          );
        } catch (e) {
          settle();
        }
      })(queries[i]);
    }
    // A slow indexer should not keep the card without any feedback.
    timer = setTimeout(finish, 30000);
  }

  function showMovieDownloadPlan(card, element) {
    var seeds = parseInt(element.Seeders, 10) || 0;
    var subtitle = [
      element.size || formatSize(element.Size),
      seeds ? seeds + ' ' + plural(seeds, 'сид', 'сида', 'сидов') : '',
      String(element.Tracker || '')
    ].filter(Boolean).join(' · ');
    Lampa.Select.show({
      title: 'Скачать фильм',
      items: [
        {
          title: String(element.Title || card.title || card.name || ''),
          subtitle: subtitle,
          action: 'download'
        },
        { title: 'Отмена', action: 'cancel' }
      ],
      onSelect: function (item) {
        if (!item || item.action !== 'download') return;
        var payload = cardDownloadPayload(card);
        payload.magnet = torrentSource(element);
        payload.title = element.Title || payload.title;
        payload.scope = 'movie';
        sendDownloads(
          [payload],
          'Скачиваю фильм: ' + shortText(card.title || card.name || payload.title, 52)
        );
      },
      onBack: function () {}
    });
  }

  function showCardDownloadMenu(card) {
    if (state.searchingPacks || state.downloading) return;
    card = card || {};
    var payload = cardDownloadPayload(card);

    if (!isSeries(card)) {
      // Searching a title that is still only a local filename would pick a
      // random release; the same rule hides the button on such cards.
      state.searchingPacks = true;
      toast('Ищу раздачу: ' + shortText(card.title || card.name || '', 40) + '…', 4000);
      findMovieDownloadRelease(card, function (element) {
        state.searchingPacks = false;
        if (!element) {
          toast('Не нашёл раздачу для скачивания', 6000);
          return;
        }
        showMovieDownloadPlan(card, element);
      });
      return;
    }

    var total = totalSeasons(card);
    var byNumber = {};
    for (var i = 0; i < (card.seasons || []).length; i++) {
      var season = card.seasons[i] || {};
      var number = parseInt(season.season_number, 10) || 0;
      if (number > 0) byNumber[number] = season;
    }
    var items = [{
      title: 'Весь сериал',
      subtitle: total ? 'Все сезоны (' + total + ')' : 'Найти полный пакет сезонов',
      action: 'series'
    }];
    if (total && total > 0) {
      for (var n = 1; n <= total; n++) {
        var info = byNumber[n] || {};
        var count = parseInt(info.episode_count || info.episodes, 10) || 0;
        items.push({
          title: 'Сезон ' + n,
          subtitle: count
            ? count + ' ' + plural(count, 'серия', 'серии', 'серий')
            : 'Все серии сезона ' + n,
          action: 'season',
          season: n
        });
      }
    }
    items.push({ title: 'Отмена', action: 'cancel' });
    Lampa.Select.show({
      title: 'Скачать: ' + shortText(card.title || card.name || '', 36),
      items: items,
      onSelect: function (item) {
        if (!item) return;
        if (item.action === 'series') {
          startSeriesDownload(payload, card, true);
          return;
        }
        if (item.action === 'season') {
          startSeasonDownload(payload, card, item.season, true);
        }
      },
      onBack: function () {}
    });
  }

  // ------------------------------------------------------------------
  // downloads tab
  // ------------------------------------------------------------------

  var DOWNLOADS_COMPONENT = 'media_downloads';
  var DOWNLOADS_STYLE_ID = 'media-downloads-style';
  var downloadsReload = null;

  function refreshDownloads() {
    if (typeof downloadsReload === 'function') {
      try { downloadsReload(); } catch (e) {}
    }
  }

  function mediaBytes(value) {
    value = Number(value) || 0;
    if (value <= 0) return '0 Б';
    var units = ['Б', 'КБ', 'МБ', 'ГБ', 'ТБ'];
    var index = 0;
    while (value >= 1024 && index < units.length - 1) {
      value /= 1024;
      index++;
    }
    return (value >= 10 ? value.toFixed(0) : value.toFixed(1)) + ' ' + units[index];
  }

  function mediaSpeed(value) {
    value = Number(value) || 0;
    return value > 0 ? mediaBytes(value) + '/с' : '';
  }

  function mediaEta(value) {
    value = Number(value) || 0;
    if (!value || value >= 8640000) return '';
    var hours = Math.floor(value / 3600);
    var minutes = Math.floor((value % 3600) / 60);
    var seconds = value % 60;
    if (hours) return hours + ' ч ' + (minutes < 10 ? '0' : '') + minutes + ' мин';
    if (minutes) return minutes + ' мин';
    return seconds + ' с';
  }

  function mediaRelative(timestamp) {
    var value = Number(timestamp) || 0;
    if (!value) return '';
    var diff = Math.max(0, Math.floor(Date.now() / 1000 - value));
    if (diff < 60) return 'только что';
    if (diff < 3600) return Math.floor(diff / 60) + ' мин назад';
    if (diff < 86400) return Math.floor(diff / 3600) + ' ч назад';
    return Math.floor(diff / 86400) + ' дн назад';
  }

  function mediaJobState(job) {
    var value = String(job.state || '');
    if (/error|missingFiles/i.test(value)) return { label: 'Ошибка', cls: 'error' };
    if (job.status === 'done') return { label: 'Готово', cls: 'done' };
    if (job.status === 'error') return { label: 'Ошибка', cls: 'error' };
    if (/paused|stopped/i.test(value)) return { label: 'Пауза', cls: 'paused' };
    if (/checking|moving|allocating/i.test(value)) return { label: 'Проверка', cls: 'wait' };
    if (/metaDL/i.test(value)) return { label: 'Метаданные', cls: 'wait' };
    if (/queuedDL|stalledDL/i.test(value)) return { label: 'Ожидание', cls: 'wait' };
    if (/uploading|stalledUP|queuedUP|forcedUP/i.test(value)) return { label: 'Готово', cls: 'done' };
    if (/downloading|forcedDL/i.test(value)) return { label: 'Скачивается', cls: 'active' };
    if (job.status === 'queued') return { label: 'В очереди', cls: 'wait' };
    return { label: job.status ? String(job.status) : 'Неизвестно', cls: 'wait' };
  }

  function mediaJobProgress(job) {
    if (typeof job.progress === 'number' && isFinite(job.progress)) {
      return Math.max(0, Math.min(100, job.progress));
    }
    return job.status === 'done' ? 100 : 0;
  }

  function mediaJobKind(job) {
    var parts = [];
    parts.push(job.media_type === 'series' ? 'Сериал' : 'Фильм');
    if (job.scope === 'series') parts.push('весь сериал');
    else if (job.scope === 'episode' && job.season) parts.push('S' + pad(job.season) + 'E' + pad(job.episode));
    else if (job.season) parts.push('S' + pad(job.season) + (job.episode ? 'E' + pad(job.episode) : ''));
    return parts.join(' · ');
  }

  var PLAYER_STYLE_ID = 'media-dl-player-style';

  // The player can be opened straight from an online card, before the
  // library (and injectDownloadsStyle) was ever visited.  Its overlay must
  // therefore carry its own stylesheet.
  function injectPlayerStyle() {
    if (document.getElementById(PLAYER_STYLE_ID)) return;
    var style = document.createElement('style');
    style.id = PLAYER_STYLE_ID;
    style.textContent = [
      '.media-dl-player-overlay{position:fixed;inset:0;z-index:2147483000;background:#000;display:flex;align-items:stretch;justify-content:stretch}',
      '.media-dl-player-host{position:absolute;inset:0;background:#000;display:block;overflow:hidden}',
      '.media-dl-player-host:focus{outline:none}',
      '.media-dl-player-error{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:14px;padding:30px;text-align:center;color:#f0f0f0;font-size:15px;line-height:1.5}',
      '.media-dl-player-error button{background:#e50914;border:0;border-radius:8px;color:#fff;padding:10px 22px;font:inherit;font-weight:600;cursor:pointer}',
      '.media-dl-player-close{position:fixed;top:10px;right:12px;z-index:2147483002;width:38px;height:38px;border-radius:50%;background:rgba(0,0,0,.55);color:#fff;font-size:26px;line-height:36px;text-align:center;cursor:pointer;user-select:none;opacity:.55;transition:opacity .15s,background .15s}',
      '.media-dl-player-close:hover{opacity:1;background:rgba(0,0,0,.8)}',
      '.media-dl-player-loading{position:fixed;inset:0;z-index:2147483001;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:16px;background:#000;color:#e8e8e8;font-size:15px;pointer-events:none}',
      '.media-dl-player-loading.hide{display:none}',
      '.media-dl-entry-status{position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);z-index:2147482000;display:flex;align-items:center;gap:14px;padding:18px 24px;border-radius:14px;background:rgba(16,16,16,.94);color:#eee;font-size:15px;box-shadow:0 16px 50px rgba(0,0,0,.55)}',
      '.media-dl-entry-ring{width:30px;height:30px;border-radius:50%;border:3px solid rgba(255,255,255,.22);border-top-color:#fff;animation:media-dl-spin 1s linear infinite}',
      '@keyframes media-dl-spin{to{transform:rotate(360deg)}}'
    ].join('\n');
    document.head.appendChild(style);
  }

  function injectDownloadsStyle() {
    if (document.getElementById(DOWNLOADS_STYLE_ID)) return;
    var style = document.createElement('style');
    style.id = DOWNLOADS_STYLE_ID;
    style.textContent = [
      '.media-downloads{position:relative;display:flex;flex-direction:column;overflow:hidden}',
      '.media-downloads__head{display:flex;align-items:baseline;justify-content:space-between;gap:1em;flex:0 0 auto;padding:1.1em 2em .2em}',
      '.media-downloads__title{font-size:1.5em;font-weight:600}',
      '.media-downloads__hint{font-size:.85em;opacity:.55;text-align:right}',
      '.media-downloads .scroll{flex:0 0 auto;min-height:0}',
      '.media-dl-list{display:flex;flex-direction:column;gap:.75em;padding:0 2em 2em}',
      '.media-dl-item{background:rgba(255,255,255,.055);border:1px solid rgba(255,255,255,.08);border-radius:14px;padding:.9em 1.1em;transition:background .15s,border-color .15s,transform .15s}',
      '.media-dl-item.focus{background:rgba(255,255,255,.14);border-color:rgba(255,255,255,.3)}',
      '.media-dl-item__top{display:flex;align-items:baseline;justify-content:space-between;gap:1em}',
      '.media-dl-item__title{font-size:1.05em;font-weight:600;line-height:1.3;word-break:break-word}',
      '.media-dl-item__badge{flex:0 0 auto;font-size:.78em;padding:.18em .62em;border-radius:999px;background:rgba(255,255,255,.12);white-space:nowrap}',
      '.media-dl-item__badge.active{background:rgba(76,175,80,.22);color:#8fe39a}',
      '.media-dl-item__badge.done{background:rgba(120,200,255,.16);color:#9fd8ff}',
      '.media-dl-item__badge.wait{background:rgba(255,193,7,.16);color:#ffd76a}',
      '.media-dl-item__badge.paused{background:rgba(158,158,158,.18);color:#cfcfcf}',
      '.media-dl-item__badge.error{background:rgba(244,67,54,.2);color:#ff9b95}',
      '.media-dl-item__bar{height:6px;border-radius:3px;background:rgba(255,255,255,.12);overflow:hidden;margin:.7em 0 .55em}',
      '.media-dl-item__fill{height:100%;width:0;border-radius:3px;background:linear-gradient(90deg,#4caf50,#8bc34a);transition:width .4s}',
      '.media-dl-item__fill.wait{background:linear-gradient(90deg,#ffb300,#ffd54f)}',
      '.media-dl-item__fill.done{background:linear-gradient(90deg,#42a5f5,#7e57c2)}',
      '.media-dl-item__fill.error{background:#e53935}',
      '.media-dl-item__meta{display:flex;flex-wrap:wrap;gap:.2em 1.1em;font-size:.88em;opacity:.82;line-height:1.45}',
      '.media-dl-item__path{font-size:.78em;opacity:.45;margin-top:.35em;word-break:break-all;line-height:1.35}',
      '.media-dl-empty{margin:1em 0;padding:1.6em;border:1px dashed rgba(255,255,255,.16);border-radius:14px;text-align:center}',
      '.media-dl-empty__title{font-size:1.15em;font-weight:600;margin-bottom:.35em}',
      '.media-dl-empty__text{font-size:.9em;opacity:.6;margin-bottom:1em}',
      '.media-dl-auth{display:inline-block;padding:.55em 1.4em;border-radius:10px;background:rgba(255,255,255,.12);cursor:pointer}',
      '.media-dl-auth.focus{background:rgba(255,255,255,.25)}',
      '.media-dl-modal{min-width:min(90vw,520px)}',
      '.media-dl-modal__row{display:flex;gap:1em;padding:.45em 0;border-bottom:1px solid rgba(255,255,255,.07)}',
      '.media-dl-modal__key{flex:0 0 8.5em;opacity:.55;font-size:.9em}',
      '.media-dl-modal__value{flex:1 1 auto;font-size:.9em;word-break:break-word}',
      '.media-dl-modal__close{margin-top:1.2em;display:inline-block;padding:.55em 1.4em;border-radius:10px;background:rgba(255,255,255,.12)}',
      '.media-dl-modal__close.focus{background:rgba(255,255,255,.25)}',
      '.media-lib-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(148px,1fr));gap:1.15em;padding:.35em .2em .7em}',
      '.media-poster{position:relative;display:flex;flex-direction:column;gap:.4em;min-width:0;cursor:pointer;transition:transform .15s}',
      '.media-poster.focus{transform:scale(1.045)}',
      '.media-poster__art{position:relative;width:100%;padding-top:150%;border-radius:12px;overflow:hidden;background:linear-gradient(135deg,rgba(80,90,120,.55),rgba(30,34,48,.85));border:1px solid rgba(255,255,255,.1);transition:border-color .15s,box-shadow .15s}',
      '.media-poster.focus .media-poster__art{border-color:rgba(255,255,255,.55);box-shadow:0 0 0 2px rgba(255,255,255,.22),0 10px 24px rgba(0,0,0,.45)}',
      '.media-poster__art img{position:absolute;top:0;left:0;width:100%;height:100%;object-fit:cover;opacity:0;transition:opacity .25s}',
      '.media-poster__art img.loaded{opacity:1}',
      '.media-poster__initials{position:absolute;top:0;left:0;right:0;bottom:0;display:flex;align-items:center;justify-content:center;font-size:1.9em;font-weight:700;opacity:.5;letter-spacing:.04em}',
      '.media-poster__badge{position:absolute;top:.45em;right:.45em;font-size:.66em;padding:.18em .5em;border-radius:999px;background:rgba(0,0,0,.62);color:#fff;white-space:nowrap}',
      '.media-poster__title{font-size:.92em;font-weight:600;line-height:1.25;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;word-break:break-word}',
      '.media-poster__sub{font-size:.77em;opacity:.55;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
      '.media-poster.media-lib-add .media-poster__art{border-style:dashed;background:transparent}',
      '.media-poster__plus{position:absolute;top:0;left:0;right:0;bottom:0;display:flex;align-items:center;justify-content:center;font-size:2.3em;opacity:.5}',
      '.media-poster__progress{position:absolute;left:0;right:0;bottom:0;height:4px;background:rgba(0,0,0,.55);z-index:2}',
      '.media-poster__progress i{display:block;height:100%;background:linear-gradient(90deg,#7cc4ff,#4f8cff)}',
      '.media-lib-top{flex:0 0 auto}',
      '.media-lib-disk{display:flex;flex-direction:column;gap:.3em;padding:0 2em .55em}',
      '.media-lib-disk:empty{display:none}',
      '.media-lib-disk__line{display:flex;align-items:center;gap:.75em;flex-wrap:wrap}',
      '.media-lib-disk__caption{font-size:.82em;font-weight:600;opacity:.75;flex:0 0 auto}',
      '.media-lib-disk__bar{flex:1 1 160px;min-width:110px;height:6px;border-radius:999px;background:rgba(255,255,255,.14);overflow:hidden}',
      '.media-lib-disk__fill{display:block;height:100%;border-radius:999px;background:linear-gradient(90deg,#7cc4ff,#4f8cff)}',
      '.media-lib-disk__text{font-size:.8em;opacity:.6;flex:0 0 auto}',
      '.media-lib-disk__cats{display:flex;flex-wrap:wrap;gap:.35em 1.2em}',
      '.media-lib-disk__cat{font-size:.79em;opacity:.52}',
      '.media-lib-section{display:flex;align-items:baseline;gap:.7em;padding:.2em .2em .1em;margin-top:.4em}',
      '.media-lib-section__title{font-size:1.05em;font-weight:600;opacity:.9}',
      '.media-lib-section__count{font-size:.8em;opacity:.5}',
      '.media-dl-item.media-lib-add{border-style:dashed;background:transparent}',
      '.media-dl-item.media-lib-add .media-dl-item__title{opacity:.8}',
      '.media-dl-item__sub{font-size:.85em;opacity:.6;margin-top:.2em}',
      '.media-lib-empty{padding:1.2em .2em;font-size:.9em;opacity:.5}',
      '.media-rename__summary{font-size:1em;font-weight:600;margin-bottom:.8em}',
      '.media-rename__list{display:flex;flex-direction:column;gap:.45em;margin-bottom:.9em}',
      '.media-rename__row{display:flex;gap:.7em;align-items:baseline;padding:.4em .6em;border-radius:8px;background:rgba(255,255,255,.045)}',
      '.media-rename__row.conflict{background:rgba(244,67,54,.16)}',
      '.media-rename__from{flex:1 1 0;min-width:0;font-size:.82em;opacity:.6;word-break:break-all}',
      '.media-rename__arrow{flex:0 0 auto;opacity:.45}',
      '.media-rename__to{flex:1 1 0;min-width:0;font-size:.86em;word-break:break-all}',
      '.media-rename__note{font-size:.8em;opacity:.5;margin-top:.4em;word-break:break-all}',
      '.media-rename__warn{font-size:.86em;color:#ff9b95;margin-top:.6em}'
    ].join('\n');
    document.head.appendChild(style);
  }

  function openJobDetails(job) {
    var info = mediaJobState(job);
    var modal = $('<div class="media-dl-modal"></div>');

    function row(key, value) {
      if (!value) return;
      modal.append(
        $('<div class="media-dl-modal__row"></div>')
          .append($('<div class="media-dl-modal__key"></div>').text(key))
          .append($('<div class="media-dl-modal__value"></div>').text(value))
      );
    }

    row('Название', job.title || job.qbt_name || '');
    row('Статус', info.label);
    row('Тип', mediaJobKind(job));
    row('Прогресс', mediaJobProgress(job).toFixed(1) + '%');
    if (job.size) row('Размер', mediaBytes(job.downloaded) + ' / ' + mediaBytes(job.size));
    if (job.dlspeed) row('Скорость', mediaSpeed(job.dlspeed));
    if (job.upspeed) row('Раздача', mediaSpeed(job.upspeed));
    if (job.eta && job.eta < 8640000) row('Осталось', mediaEta(job.eta));
    if (typeof job.seeds === 'number') row('Сиды', String(job.seeds));
    if (job.qbt_name) row('Раздача', job.qbt_name);
    if (job.dest) row('Куда', job.dest);

    var close = $('<div class="button selector media-dl-modal__close">Закрыть</div>');
    close.on('hover:enter', function () {
      try { Lampa.Modal.close(); } catch (e) {}
      try { Lampa.Controller.toggle('content'); } catch (e) {}
    });
    modal.append(close);

    try {
      Lampa.Modal.open({
        title: 'Скачивание',
        html: modal,
        size: 'medium',
        onBack: function () {
          Lampa.Modal.close();
          Lampa.Controller.toggle('content');
        }
      });
    } catch (e) {
      toast('Не удалось открыть детали', 3000);
    }
  }

  // ------------------------------------------------------------------
  // shared dialogs (select / confirm / text input)
  // ------------------------------------------------------------------

  function showSelect(title, items, onSelect, onBack, onDraw) {
    if (!window.Lampa || !Lampa.Select || !Lampa.Select.show) {
      return false;
    }
    Lampa.Select.show({
      title: title,
      items: items,
      onSelect: function (item) {
        if (onSelect) onSelect(item);
      },
      onBack: onBack || function () {},
      onDraw: onDraw
    });
    return true;
  }

  function showConfirm(title, text, yesText, onConfirm) {
    showSelect(
      title,
      [
        { title: yesText || 'Да', action: 'yes' },
        { title: 'Отмена', action: 'no' }
      ],
      function (item) {
        if (item && item.action === 'yes') onConfirm();
      }
    );
  }

  // Lampa defaults to its own on-screen keyboard, which also swallows real
  // keystrokes in the desktop/electron builds.  Use the integrated (native)
  // input there and keep the on-screen keyboard for TV remotes.
  function inputKeyboardMode() {
    var mode = 'lampa';
    try {
      var platform = window.Lampa && Lampa.Platform;
      if (platform) {
        var desktop = false;
        if (platform.desktop) desktop = platform.desktop();
        if (!desktop && platform.is) {
          desktop = platform.is('browser') || platform.is('electron');
        }
        if (!desktop && platform.macOS) desktop = platform.macOS();
        if (!desktop && platform.screen) desktop = platform.screen('mobile');
        // A Linux/Chrome desktop is not always reported as "browser" by
        // Lampa, so use a fine pointer as a final hint (TV remotes are not
        // fine pointers).
        if (!desktop && platform.tv && !platform.tv() && window.matchMedia) {
          try { desktop = window.matchMedia('(pointer: fine)').matches; } catch (e) {}
        }
        if (desktop) mode = 'integrate';
      }
    } catch (e) {}
    return mode;
  }

  var promptGuardUntil = 0;
  var promptGuardKey = '';

  function claimsPrompt(title) {
    // Lampa fires both a synthesized hover:enter and a native click for a
    // selector.  Two handlers can therefore ask for the same input dialog
    // within one frame; opening it twice leaves a second dialog behind.
    // Different dialogs (title → year) are still allowed back to back.
    var now = Date.now();
    var key = String(title || '');
    if (now < promptGuardUntil && promptGuardKey === key) return false;
    promptGuardUntil = now + 500;
    promptGuardKey = key;
    return true;
  }

  function promptText(title, value, callback) {
    if (!claimsPrompt(title)) return;
    var before = controllerName();
    if (window.Lampa && Lampa.Input && Lampa.Input.edit) {
      Lampa.Input.edit(
        {
          title: title,
          value: value || '',
          nosave: true,
          keyboard: inputKeyboardMode()
        },
        function (result) {
          restoreController(before);
          result = String(result || '').trim();
          if (result) callback(result);
        }
      );
    } else {
      var answer = window.prompt(title, value || '');
      if (answer) callback(String(answer).trim());
    }
  }

  // Same dialog, but an empty answer is meaningful (year/TMDB/IMDB are
  // optional during manual re-identification).
  function promptOptionalText(title, value, callback) {
    if (!claimsPrompt(title)) return;
    var before = controllerName();
    if (window.Lampa && Lampa.Input && Lampa.Input.edit) {
      Lampa.Input.edit(
        {
          title: title,
          value: value || '',
          nosave: true,
          keyboard: inputKeyboardMode()
        },
        function (result) {
          restoreController(before);
          callback(String(result || '').trim());
        }
      );
    } else {
      var answer = window.prompt(title, value || '');
      callback(answer === null ? '' : String(answer).trim());
    }
  }

  // ------------------------------------------------------------------
  // autoplay preferences and search priority
  // ------------------------------------------------------------------

  var AUTOPLAY_PREFS_KEY = 'media_autoplay_prefs_v1';
  var QUERY_VARIANTS_KEY = 'media_query_variants_v1';
  var prefsAsking = false;
  var prefsWaiters = [];

  // The first three entries keep their historical values.  Every other
  // language is appended from LANGUAGE_DEFS so the voice-over picker covers
  // the languages trackers actually tag in release names.
  var AUDIO_PREFS = [
    { value: 'ru', title: 'Русская', subtitle: 'Дубляж, многоголосая или одноголосая' },
    { value: 'original', title: 'Оригинальная дорожка', subtitle: 'Язык оригинала' },
    { value: 'any', title: 'Любая', subtitle: 'Главное — совпадение названия' }
  ];

  var SUBTITLE_PREFS = [
    { value: 'ru', title: 'Русские', subtitle: 'Русский язык' }
  ];

  (function () {
    for (var i = 0; i < LANGUAGE_DEFS.length; i++) {
      var def = LANGUAGE_DEFS[i];
      if (def.code === 'ru') continue;
      AUDIO_PREFS.push({
        value: def.code,
        title: def.title,
        subtitle: 'Озвучка на этом языке (' + def.short + ')'
      });
      SUBTITLE_PREFS.push({
        value: def.code,
        title: def.title,
        subtitle: 'Субтитры на этом языке (' + def.short + ')'
      });
    }
    SUBTITLE_PREFS.push(
      { value: 'original', title: 'Язык оригинала', subtitle: 'Как в оригинальной дорожке' },
      { value: 'auto', title: 'Как в Lampa', subtitle: 'Настройка «Субтитры при старте»' },
      { value: 'any', title: 'Любые доступные', subtitle: 'Первый подходящий трек' },
      { value: 'none', title: 'Не включать', subtitle: 'Субтитры только вручную' }
    );
  })();

  var QUALITY_PREFS = [
    { value: '2160p', title: '4K / 2160p', subtitle: 'Максимальное качество, включая 8K' },
    { value: '1440p', title: '1440p', subtitle: 'Выше Full HD, ниже 4K' },
    { value: '1080p', title: '1080p', subtitle: 'Баланс качества и скорости' },
    { value: '720p', title: '720p', subtitle: 'Меньше размер, быстрее старт' },
    { value: 'best', title: 'Наилучшее доступное', subtitle: '8K/4K, затем 1440p, 1080p, 720p' },
    { value: 'any', title: 'Любое', subtitle: 'Не сужать выбор по качеству' }
  ];

  var QUERY_VARIANT_DEFS = [
    { key: 'base', title: 'Точный запрос', subtitle: 'Название, с которым открыта карточка', locked: true },
    { key: 'original', title: 'Оригинальное название', subtitle: 'Английское или исходное имя релиза' },
    { key: 'localized', title: 'Локализованное название', subtitle: 'Русское название' },
    { key: 'synonyms', title: 'Синонимы', subtitle: 'Альтернативные названия и часть до двоеточия' },
    { key: 'translit', title: 'Транслитерация', subtitle: 'Русское название латиницей' },
    { key: 'numerals', title: 'Цифры и римские числа', subtitle: 'Season IV ↔ Season 4, Часть II ↔ Часть 2' },
    { key: 'articles', title: 'Артикли', subtitle: 'The Kitchen ↔ Kitchen' },
    { key: 'season', title: 'Сезон', subtitle: 'S01, season 1, 1 сезон' },
    { key: 'year', title: 'Год', subtitle: 'Название + год выхода' }
  ];

  function defaultAutoplayPrefs() {
    return { audio: 'ru', subtitles: 'ru', quality: '1080p' };
  }

  function loadAutoplayPrefs() {
    var prefs = null;
    try {
      var raw = localStorage.getItem(AUTOPLAY_PREFS_KEY);
      if (raw) prefs = JSON.parse(raw);
    } catch (e) {}
    if (!prefs || typeof prefs !== 'object') return null;

    var audio = String(prefs.audio || '');
    var subtitles = String(prefs.subtitles || '');
    var quality = String(prefs.quality || '');
    var okAudio = false;
    var okSubtitles = false;
    var okQuality = false;
    for (var i = 0; i < AUDIO_PREFS.length; i++) {
      if (AUDIO_PREFS[i].value === audio) okAudio = true;
    }
    for (var s = 0; s < SUBTITLE_PREFS.length; s++) {
      if (SUBTITLE_PREFS[s].value === subtitles) okSubtitles = true;
    }
    for (var j = 0; j < QUALITY_PREFS.length; j++) {
      if (QUALITY_PREFS[j].value === quality) okQuality = true;
    }
    if (!okAudio || !okQuality) return null;
    // Settings saved before subtitle preferences existed keep working and
    // inherit the previous Russian-first behaviour.
    if (!okSubtitles) subtitles = 'ru';
    return { audio: audio, subtitles: subtitles, quality: quality };
  }

  function saveAutoplayPrefs(prefs) {
    try {
      localStorage.setItem(AUTOPLAY_PREFS_KEY, JSON.stringify({
        audio: prefs.audio,
        subtitles: prefs.subtitles,
        quality: prefs.quality
      }));
    } catch (e) {}
  }

  function autoplayPrefs() {
    return loadAutoplayPrefs() || defaultAutoplayPrefs();
  }

  // ------------------------------------------------------------------
  // per-title autoplay overrides
  //
  // The global wizard is fine for most titles, but one series may need a
  // different voice-over, a 4K preference, or no automatic start at all.
  // Overrides are keyed by TMDB id when it is known, otherwise by the same
  // normalized title + year pair used by the local history cleanup.
  // ------------------------------------------------------------------

  var AUTOPLAY_TITLE_KEY = 'media_autoplay_titles_v1';
  var autoplayTitleMap = null;

  function autoplayAudioValid(value) {
    value = String(value || '');
    for (var i = 0; i < AUDIO_PREFS.length; i++) {
      if (AUDIO_PREFS[i].value === value) return true;
    }
    return false;
  }

  function autoplaySubtitlesValid(value) {
    value = String(value || '');
    for (var i = 0; i < SUBTITLE_PREFS.length; i++) {
      if (SUBTITLE_PREFS[i].value === value) return true;
    }
    return false;
  }

  function autoplayQualityValid(value) {
    value = String(value || '');
    for (var i = 0; i < QUALITY_PREFS.length; i++) {
      if (QUALITY_PREFS[i].value === value) return true;
    }
    return false;
  }

  function loadAutoplayTitles() {
    if (autoplayTitleMap) return autoplayTitleMap;
    autoplayTitleMap = {};
    try {
      var raw = localStorage.getItem(AUTOPLAY_TITLE_KEY);
      var parsed = raw ? JSON.parse(raw) : null;
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        autoplayTitleMap = parsed;
      }
    } catch (e) {}
    return autoplayTitleMap;
  }

  function saveAutoplayTitles() {
    try {
      localStorage.setItem(AUTOPLAY_TITLE_KEY, JSON.stringify(autoplayTitleMap || {}));
    } catch (e) {}
  }

  function autoplayKindOf(card, kind) {
    if (kind === 'series' || kind === 'movies') return kind;
    card = card || {};
    if (card._local && card._local.kind) return card._local.kind;
    if (card.media_type === 'tv' || card.media_type === 'series' ||
        card.name || card.first_air_date) return 'series';
    return 'movies';
  }

  function autoplayTitleKeys(kind, card) {
    card = card || {};
    kind = autoplayKindOf(card, kind);
    var tmdbid = String(
      card.tmdbid ||
      (String(card.source || '') === 'tmdb' ? card.id : '') ||
      (card._local && card._local.tmdbid) || ''
    ).replace(/\D/g, '');
    var title = String(
      card.title || card.name ||
      (card._local && (card._local.title || card._local.name)) || ''
    );
    var year = String(
      card.year || card.release_date || card.first_air_date ||
      (card._local && card._local.year) || ''
    ).match(/((?:19|20)\d{2})/);
    var normalized = normalizeText(title);
    var keys = [];
    if (tmdbid) keys.push(kind + ':tmdb:' + tmdbid);
    // Keep a title/year alias too: a library tile may not have a TMDB id
    // while the online card does, and vice versa.  Both must edit the same
    // series.
    if (normalized) {
      keys.push(kind + ':name:' + normalized + ':' + (year ? year[1] : ''));
    }
    return keys;
  }

  function autoplayTitleOverride(kind, card) {
    var keys = autoplayTitleKeys(kind, card);
    if (!keys.length) return null;
    var map = loadAutoplayTitles();
    for (var i = 0; i < keys.length; i++) {
      var value = map[keys[i]];
      if (value && typeof value === 'object') return value;
    }
    return null;
  }

  function autoplayTitleSet(kind, card, patch) {
    var keys = autoplayTitleKeys(kind, card);
    if (!keys.length) return false;
    var map = loadAutoplayTitles();
    patch = patch || {};
    for (var k = 0; k < keys.length; k++) {
      var key = keys[k];
      var current = map[key] && typeof map[key] === 'object' ? map[key] : {};
      if (Object.prototype.hasOwnProperty.call(patch, 'audio')) {
        if (autoplayAudioValid(patch.audio)) current.audio = String(patch.audio);
        else delete current.audio;
      }
      if (Object.prototype.hasOwnProperty.call(patch, 'subtitles')) {
        if (autoplaySubtitlesValid(patch.subtitles)) current.subtitles = String(patch.subtitles);
        else delete current.subtitles;
      }
      if (Object.prototype.hasOwnProperty.call(patch, 'quality')) {
        if (autoplayQualityValid(patch.quality)) current.quality = String(patch.quality);
        else delete current.quality;
      }
      if (Object.prototype.hasOwnProperty.call(patch, 'auto')) {
        current.auto = Boolean(patch.auto);
      }
      if (current.audio || current.subtitles || current.quality ||
          typeof current.auto === 'boolean') {
        map[key] = current;
      } else {
        delete map[key];
      }
    }
    saveAutoplayTitles();
    return true;
  }

  function autoplayTitleClear(kind, card) {
    var keys = autoplayTitleKeys(kind, card);
    if (!keys.length) return;
    var map = loadAutoplayTitles();
    var changed = false;
    for (var i = 0; i < keys.length; i++) {
      if (map[keys[i]]) {
        delete map[keys[i]];
        changed = true;
      }
    }
    if (changed) saveAutoplayTitles();
  }

  // Effective settings for one card.  A missing override field inherits the
  // global choice, so changing the global settings still affects every title
  // that was not explicitly customized.
  function autoplayPrefsFor(card, kind) {
    var prefs = autoplayPrefs();
    var override = autoplayTitleOverride(kind, card);
    if (override) {
      if (autoplayAudioValid(override.audio)) prefs.audio = String(override.audio);
      if (autoplaySubtitlesValid(override.subtitles)) prefs.subtitles = String(override.subtitles);
      if (autoplayQualityValid(override.quality)) prefs.quality = String(override.quality);
    }
    return prefs;
  }

  function seriesAutoplayEnabled(card) {
    var override = autoplayTitleOverride('series', card);
    if (override && typeof override.auto === 'boolean') return override.auto;
    try { return localStorage.getItem('media_autoseries') !== 'false'; } catch (e) {}
    return true;
  }

  function audioPrefTitle(value) {
    if (value === 'original') return 'Оригинал';
    if (value === 'any') return 'Любая';
    var def = languageDef(value);
    if (def) return def.title;
    return 'Русская';
  }

  function subtitlePrefTitle(value) {
    if (value === 'none') return 'Не включать';
    if (value === 'auto') return 'Как в Lampa';
    if (value === 'original') return 'Язык оригинала';
    if (value === 'any') return 'Любые доступные';
    var def = languageDef(value);
    return def ? def.title : 'Русские';
  }

  function qualityPrefTitle(value) {
    for (var i = 0; i < QUALITY_PREFS.length; i++) {
      if (QUALITY_PREFS[i].value === value) return QUALITY_PREFS[i].title;
    }
    return '1080p';
  }

  function chooseAutoplayPref(kind, prefs, done) {
    var source = kind === 'subtitles' ? SUBTITLE_PREFS :
      (kind === 'audio' ? AUDIO_PREFS : QUALITY_PREFS);
    var field = kind === 'subtitles' ? 'subtitles' : kind;
    var title = kind === 'subtitles' ? 'Субтитры для автозапуска' :
      (kind === 'audio' ? 'Озвучка для автозапуска' : 'Качество для автозапуска');
    var items = [];
    for (var i = 0; i < source.length; i++) {
      items.push({
        title: source[i].title,
        subtitle: source[i].subtitle,
        value: source[i].value,
        selected: prefs[field] === source[i].value
      });
    }
    showSelect(
      title,
      items,
      function (choice) {
        if (!choice || !choice.value) return;
        prefs[field] = choice.value;
        done(true);
      },
      function () { done(false); }
    );
  }

  function openAutoplayWizard(done) {
    var prefs = loadAutoplayPrefs() || defaultAutoplayPrefs();
    chooseAutoplayPref('audio', prefs, function (ok) {
      if (!ok) { done(null); return; }
      chooseAutoplayPref('subtitles', prefs, function (ok2) {
        if (!ok2) { done(null); return; }
        chooseAutoplayPref('quality', prefs, function (ok3) {
          if (!ok3) { done(null); return; }
          saveAutoplayPrefs(prefs);
          toast(
            'Автозапуск: ' + audioPrefTitle(prefs.audio) + ' · ' +
            subtitlePrefTitle(prefs.subtitles) + ' · ' + qualityPrefTitle(prefs.quality),
            4500
          );
          done(prefs);
        });
      });
    });
  }

  function ensureAutoplayPrefs(callback) {
    var prefs = loadAutoplayPrefs();
    if (prefs) {
      callback(prefs);
      return;
    }
    if (prefsAsking) {
      prefsWaiters.push(callback);
      return;
    }
    prefsAsking = true;
    prefsWaiters.push(callback);
    openAutoplayWizard(function (chosen) {
      prefsAsking = false;
      var waiters = prefsWaiters.slice();
      prefsWaiters = [];
      var value = chosen || autoplayPrefs();
      for (var i = 0; i < waiters.length; i++) {
        try { waiters[i](value); } catch (e) {}
      }
    });
  }

  function openAutoplaySettings() {
    var prefs = autoplayPrefs();
    showSelect(
      'Автозапуск',
      [
        {
          title: 'Озвучка: ' + audioPrefTitle(prefs.audio),
          subtitle: 'Язык дорожки при выборе раздачи',
          action: 'audio'
        },
        {
          title: 'Субтитры: ' + subtitlePrefTitle(prefs.subtitles),
          subtitle: 'Язык субтитров при старте',
          action: 'subtitles'
        },
        {
          title: 'Качество: ' + qualityPrefTitle(prefs.quality),
          subtitle: 'Приоритет разрешения',
          action: 'quality'
        },
        {
          title: 'Для конкретного сериала…',
          subtitle: 'Свои озвучка, субтитры, качество и автозапуск',
          action: 'series'
        },
        {
          title: 'Приоритет поиска…',
          subtitle: 'Синонимы, транслитерация и порядок запросов',
          action: 'queries'
        },
        {
          title: 'Сбросить настройки',
          subtitle: 'Спросить заново при следующем запуске',
          action: 'reset'
        },
        { title: 'Закрыть', action: 'close' }
      ],
      function (choice) {
        if (!choice) return;
        if (choice.action === 'audio') {
          chooseAutoplayPref('audio', prefs, function (ok) {
            if (ok) {
              saveAutoplayPrefs(prefs);
              toast('Озвучка: ' + audioPrefTitle(prefs.audio), 3000);
            }
            openAutoplaySettings();
          });
        } else if (choice.action === 'subtitles') {
          chooseAutoplayPref('subtitles', prefs, function (ok) {
            if (ok) {
              saveAutoplayPrefs(prefs);
              toast('Субтитры: ' + subtitlePrefTitle(prefs.subtitles), 3000);
            }
            openAutoplaySettings();
          });
        } else if (choice.action === 'quality') {
          chooseAutoplayPref('quality', prefs, function (ok) {
            if (ok) {
              saveAutoplayPrefs(prefs);
              toast('Качество: ' + qualityPrefTitle(prefs.quality), 3000);
            }
            openAutoplaySettings();
          });
        } else if (choice.action === 'series') {
          openSeriesAutoplayPicker();
        } else if (choice.action === 'queries') {
          openQuerySettings();
        } else if (choice.action === 'reset') {
          try { localStorage.removeItem(AUTOPLAY_PREFS_KEY); } catch (e) {}
          toast('Настройки сброшены — спрошу при следующем запуске', 4000);
          openAutoplaySettings();
        }
      }
    );
  }

  function autoplayTitleText(kind, card) {
    var title = String(
      (card && (card.title || card.name)) ||
      (card && card._local && (card._local.title || card._local.name)) || ''
    );
    return shortText(title || (kind === 'series' ? 'Сериал' : 'Фильм'), 42);
  }

  // Languages actually present in the torrent results already loaded for the
  // open card.  Shown in the per-title dialog so the picker is grounded in
  // what the trackers returned, not just a static list.
  function detectedLanguageSummary() {
    var counts = {};
    var items = state.torrentItems || [];
    for (var i = 0; i < items.length; i++) {
      var raw = String(items[i] && items[i].element && items[i].element.Title || '');
      var codes = releaseLanguageKeys(raw);
      for (var j = 0; j < codes.length; j++) {
        counts[codes[j]] = (counts[codes[j]] || 0) + 1;
      }
    }
    var codes = Object.keys(counts);
    if (!codes.length) return '';
    var priority = { ru: 0, uk: 1, en: 2 };
    codes.sort(function (a, b) {
      var pa = priority[a] === undefined ? 10 : priority[a];
      var pb = priority[b] === undefined ? 10 : priority[b];
      if (pa !== pb) return pa - pb;
      return counts[b] - counts[a];
    });
    var parts = [];
    for (var k = 0; k < codes.length && k < 8; k++) {
      var def = languageDef(codes[k]);
      if (def) parts.push(def.title + ' (' + counts[codes[k]] + ')');
    }
    return parts.join(', ');
  }

  function autoplayAudioTitleSub(overrideValue, kind, foundLanguages) {
    var text = autoplayAudioValid(overrideValue)
      ? 'Своя настройка для этого ' + (kind === 'series' ? 'сериала' : 'фильма')
      : 'Как в общих настройках';
    if (foundLanguages) text += ' · в раздачах: ' + shortText(foundLanguages, 90);
    return text;
  }

  function autoplaySubtitlesTitleSub(overrideValue, kind) {
    return autoplaySubtitlesValid(overrideValue)
      ? 'Своя настройка для этого ' + (kind === 'series' ? 'сериала' : 'фильма')
      : 'Как в общих настройках';
  }

  function openTitleAutoplaySettings(kind, card, done) {
    kind = autoplayKindOf(card, kind);
    card = card || {};
    state.titleAutoplayOpen = true;
    function finish() {
      state.titleAutoplayOpen = false;
      if (typeof done === 'function') done();
    }
    var override = autoplayTitleOverride(kind, card) || {};
    var effective = autoplayPrefsFor(card, kind);
    var auto = kind === 'series' ? seriesAutoplayEnabled(card) : true;
    var foundLanguages = detectedLanguageSummary();
    var items = [
      {
        title: 'Озвучка: ' + audioPrefTitle(effective.audio),
        subtitle: autoplayAudioTitleSub(override.audio, kind, foundLanguages),
        action: 'audio'
      },
      {
        title: 'Субтитры: ' + subtitlePrefTitle(effective.subtitles),
        subtitle: autoplaySubtitlesTitleSub(override.subtitles, kind),
        action: 'subtitles'
      },
      {
        title: 'Качество: ' + qualityPrefTitle(effective.quality),
        subtitle: autoplayQualityValid(override.quality)
          ? 'Своя настройка для этого ' + (kind === 'series' ? 'сериала' : 'фильма')
          : 'Как в общих настройках',
        action: 'quality'
      }
    ];
    if (kind === 'series') {
      items.push({
        title: 'Запускать автоматически: ' + (auto ? 'Да' : 'Нет'),
        subtitle: auto
          ? 'Карточка сразу ищет раздачу'
          : 'Карточка откроется без автозапуска',
        action: 'auto'
      });
    }
    items.push(
      {
        title: 'Общие настройки…',
        subtitle: 'Для всех фильмов и сериалов',
        action: 'global'
      },
      {
        title: 'Сбросить для этого ' + (kind === 'series' ? 'сериала' : 'фильма'),
        subtitle: 'Вернуть общие озвучку, субтитры и качество',
        action: 'reset'
      },
      { title: 'Закрыть', action: 'close' }
    );
    var opened = showSelect(
      'Автозапуск: ' + autoplayTitleText(kind, card),
      items,
      function (choice) {
        if (!choice) { finish(); return; }
        if (choice.action === 'audio') {
          chooseAutoplayPref('audio', effective, function (ok) {
            if (ok) {
              autoplayTitleSet(kind, card, { audio: effective.audio });
              toast('Озвучка для «' + autoplayTitleText(kind, card) + '»: ' +
                audioPrefTitle(effective.audio), 3500);
            }
            openTitleAutoplaySettings(kind, card, done);
          });
          return;
        }
        if (choice.action === 'subtitles') {
          chooseAutoplayPref('subtitles', effective, function (ok) {
            if (ok) {
              autoplayTitleSet(kind, card, { subtitles: effective.subtitles });
              toast('Субтитры для «' + autoplayTitleText(kind, card) + '»: ' +
                subtitlePrefTitle(effective.subtitles), 3500);
            }
            openTitleAutoplaySettings(kind, card, done);
          });
          return;
        }
        if (choice.action === 'quality') {
          chooseAutoplayPref('quality', effective, function (ok) {
            if (ok) {
              autoplayTitleSet(kind, card, { quality: effective.quality });
              toast('Качество для «' + autoplayTitleText(kind, card) + '»: ' +
                qualityPrefTitle(effective.quality), 3500);
            }
            openTitleAutoplaySettings(kind, card, done);
          });
          return;
        }
        if (choice.action === 'auto') {
          autoplayTitleSet(kind, card, { auto: !auto });
          toast(!auto ? 'Автозапуск сериала включён' : 'Автозапуск сериала выключен', 3500);
          openTitleAutoplaySettings(kind, card, done);
          return;
        }
        if (choice.action === 'global') {
          finish();
          openAutoplaySettings();
          return;
        }
        if (choice.action === 'reset') {
          autoplayTitleClear(kind, card);
          toast('Для этого ' + (kind === 'series' ? 'сериала' : 'фильма') +
            ' снова действуют общие настройки', 4000);
          openTitleAutoplaySettings(kind, card, done);
          return;
        }
        finish();
      },
      function () { finish(); }
    );
    if (!opened) finish();
  }

  function openSeriesAutoplayPicker() {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { openSeriesAutoplayPicker(); });
      return;
    }
    function show(list) {
      if (!list || !list.length) {
        toast('В медиатеке пока нет сериалов', 4000);
        openAutoplaySettings();
        return;
      }
      var items = [];
      for (var i = 0; i < list.length; i++) {
        var item = list[i] || {};
        var card = {
          _local: { kind: 'series' },
          media_type: 'tv',
          title: item.title || item.name || '',
          name: item.title || item.name || '',
          tmdbid: item.tmdbid || '',
          year: item.year || '',
          videos: item.videos || 0
        };
        var prefs = autoplayPrefsFor(card, 'series');
        var auto = seriesAutoplayEnabled(card);
        var parts = [
          audioPrefTitle(prefs.audio),
          subtitlePrefTitle(prefs.subtitles),
          qualityPrefTitle(prefs.quality)
        ];
        if (!auto) parts.push('автозапуск выключен');
        items.push({
          title: item.title || item.name || 'Без названия',
          subtitle: parts.join(' · '),
          item: item
        });
      }
      items.push({ title: 'Закрыть', action: 'close' });
      showSelect(
        'Автозапуск сериала',
        items,
        function (choice) {
          if (!choice) return;
          if (choice.item) openTitleAutoplaySettings('series', choice.item);
        }
      );
    }
    var cached = librarySectionsCache.series || [];
    if (cached.length) {
      show(cached.slice());
      return;
    }
    getApi('/library?type=series', token, function (err, data) {
      if (err) {
        toast('Не удалось загрузить сериалы: ' + ((err && err.message) || 'ошибка'), 5000);
        return;
      }
      var sections = (data && data.sections) || {};
      var list = sections.series || sections[Object.keys(sections)[0]] || [];
      librarySectionsCache.series = list;
      show(list);
    });
  }

  function defaultQueryVariants() {
    var out = [];
    for (var i = 0; i < QUERY_VARIANT_DEFS.length; i++) out.push(QUERY_VARIANT_DEFS[i].key);
    return out;
  }

  function queryVariantDef(key) {
    for (var i = 0; i < QUERY_VARIANT_DEFS.length; i++) {
      if (QUERY_VARIANT_DEFS[i].key === key) return QUERY_VARIANT_DEFS[i];
    }
    return null;
  }

  function loadQueryConfig() {
    var saved = null;
    try {
      saved = JSON.parse(localStorage.getItem(QUERY_VARIANTS_KEY) || 'null');
    } catch (e) {}

    var known = {};
    var i;
    for (i = 0; i < QUERY_VARIANT_DEFS.length; i++) {
      known[QUERY_VARIANT_DEFS[i].key] = true;
    }

    var savedOrder = [];
    var enabledList = null;
    if (saved && Object.prototype.toString.call(saved) === '[object Array]') {
      savedOrder = saved;
    } else if (saved && Object.prototype.toString.call(saved.order) === '[object Array]') {
      savedOrder = saved.order;
      if (Object.prototype.toString.call(saved.enabled) === '[object Array]') {
        enabledList = saved.enabled;
      }
    }

    var order = [];
    for (i = 0; i < savedOrder.length; i++) {
      var key = String(savedOrder[i] || '');
      if (known[key] && order.indexOf(key) < 0) order.push(key);
    }
    var defaults = defaultQueryVariants();
    for (i = 0; i < defaults.length; i++) {
      if (order.indexOf(defaults[i]) < 0) order.push(defaults[i]);
    }
    var baseIndex = order.indexOf('base');
    if (baseIndex > 0) {
      order.splice(baseIndex, 1);
      order.unshift('base');
    }

    var enabled = {};
    for (i = 0; i < QUERY_VARIANT_DEFS.length; i++) {
      var defKey = QUERY_VARIANT_DEFS[i].key;
      enabled[defKey] = enabledList ? enabledList.indexOf(defKey) >= 0 : true;
    }
    enabled.base = true;

    return { order: order, enabled: enabled };
  }

  function saveQueryConfig(cfg) {
    var enabled = [];
    for (var i = 0; i < cfg.order.length; i++) {
      if (cfg.enabled[cfg.order[i]]) enabled.push(cfg.order[i]);
    }
    try {
      localStorage.setItem(QUERY_VARIANTS_KEY, JSON.stringify({
        order: cfg.order,
        enabled: enabled
      }));
    } catch (e) {}
  }

  function openQuerySettings() {
    var cfg = loadQueryConfig();
    var items = [];
    for (var i = 0; i < cfg.order.length; i++) {
      var key = cfg.order[i];
      var def = queryVariantDef(key);
      if (!def) continue;
      items.push({
        title: (i + 1) + '. ' + def.title,
        subtitle: (cfg.enabled[key] ? 'включено' : 'выключено') + ' · ' + def.subtitle,
        key: key,
        action: 'item'
      });
    }
    items.push({ title: 'Готово', action: 'close' });

    showSelect('Приоритет поиска', items, function (choice) {
      if (!choice || choice.action === 'close') return;
      openQueryVariantActions(choice.key);
    });
  }

  function openQueryVariantActions(key) {
    var cfg = loadQueryConfig();
    var def = queryVariantDef(key);
    if (!def) return;
    var index = cfg.order.indexOf(key);
    var items = [];

    if (key !== 'base') {
      items.push({
        title: cfg.enabled[key] ? 'Выключить вариант' : 'Включить вариант',
        action: 'toggle'
      });
    }
    if (key !== 'base' && index > 1) {
      items.push({ title: 'Поднять приоритет', action: 'up' });
    }
    if (key !== 'base' && index < cfg.order.length - 1) {
      items.push({ title: 'Опустить приоритет', action: 'down' });
    }
    items.push({ title: 'Назад', action: 'back' });

    showSelect(def.title, items, function (choice) {
      if (!choice || choice.action === 'back') {
        openQuerySettings();
        return;
      }
      if (choice.action === 'toggle') cfg.enabled[key] = !cfg.enabled[key];
      if (choice.action === 'up' && index > 1) {
        cfg.order[index] = cfg.order[index - 1];
        cfg.order[index - 1] = key;
      }
      if (choice.action === 'down' && index < cfg.order.length - 1 && index > 0) {
        cfg.order[index] = cfg.order[index + 1];
        cfg.order[index + 1] = key;
      }
      saveQueryConfig(cfg);
      openQuerySettings();
    });
  }

  function libraryRootName(kind) {
    return kind === 'series' ? 'сериалы' : 'фильмы';
  }

  function libraryKindOfJob(job) {
    return job && job.media_type === 'series' ? 'series' : 'movies';
  }

  function jobRelFolder(job, kind) {
    var marker = '/content/' + kind + '/';
    var dest = String((job && job.dest) || '').replace(/\\/g, '/');
    var index = dest.indexOf(marker);
    if (index < 0) return '';
    // Keep the exact destination folder (a season folder for series).  The
    // move picker must still offer its parent show folder and sibling
    // seasons, not hide the whole show.
    return dest.slice(index + marker.length).replace(/\/+$/, '');
  }

  /**
   * Folder picker.  Uses the real directory tree (not just the media
   * sections) so plain/ordinary folders, including nested ones, can be a
   * move target.  Also lets the user create a new folder on the spot.
   */
  function chooseLibraryFolder(kind, excludeRel, callback) {
    var token = getToken();
    if (!token) return;
    var excluded = String(excludeRel || '').replace(/^\/+|\/+$/g, '');
    getApi('/library/folders?type=' + encodeURIComponent(kind), token, function (err, data) {
      if (err) {
        toast('Не удалось получить папки: ' + (err.message || 'сеть'), 5000);
        return;
      }
      var folders = (data && data.folders) || [];
      var options = [{ title: 'Корень медиатеки', subtitle: 'без вложенной папки', folder: '' }];
      for (var i = 0; i < folders.length; i++) {
        var rel = String(folders[i].rel || '').replace(/^\/+|\/+$/g, '');
        if (!rel) continue;
        if (excluded && (rel === excluded || rel.indexOf(excluded + '/') === 0)) continue;
        options.push({
          title: folders[i].name || rel,
          subtitle: rel,
          folder: rel
        });
      }
      options.push({ title: '＋ Новая папка…', action: 'new' });

      showSelect(
        'Куда переместить',
        options,
        function (item) {
          if (!item) return;
          if (item.action === 'new') {
            promptText('Название новой папки', '', function (name) {
              api('/library/mkdir', { type: kind, name: name, parent: '' }, token, function (err2) {
                if (err2) {
                  toast('Не удалось создать папку: ' + (err2.message || 'ошибка'), 5000);
                  return;
                }
                callback(name);
              });
            });
            return;
          }
          callback(item.folder || '');
        }
      );
    });
  }

  function libraryFolderParent(rel) {
    var parts = String(rel || '').replace(/^\/+|\/+$/g, '').split('/');
    parts.pop();
    return parts.join('/');
  }

  // A folder can be moved as a folder (target/name) or by its contents
  // (files land directly in the target).  When the target is already the
  // folder's parent, only the contents option makes sense.
  function chooseMoveMode(target, isDir, itemParent, callback) {
    if (!isDir) {
      callback('folder');
      return;
    }
    var targetName = target ? String(target).split('/').pop() : 'Корень медиатеки';
    if (itemParent !== undefined && String(itemParent || '') === String(target || '')) {
      // Already in this folder: moving the folder itself is a no-op, so offer
      // to move its contents.  At the library root keep the no-op instead of
      // dumping a whole show's files into the root by accident.
      callback(target ? 'contents' : 'folder');
      return;
    }
    showSelect(
      'Как переместить',
      [
        { title: 'Папкой', subtitle: 'Внутрь «' + targetName + '»', action: 'folder' },
        { title: 'Только содержимое', subtitle: 'Файлы лягут прямо в «' + targetName + '»', action: 'contents' }
      ],
      function (choice) {
        if (choice && choice.action) callback(choice.action);
      }
    );
  }

  function gatherLibraryItems(kind, target, sources, token, done) {
    api(
      '/library/gather',
      { type: kind, target_folder: target, sources: sources },
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось переместить: ' + (err.message || 'ошибка'), 6000);
          return;
        }
        var moved = Number(data && data.result && data.result.moved) || 0;
        toast(moved ? ('Перенесено файлов: ' + moved) : 'Файлы уже в этой папке', 4000);
        if (done) done(data);
      }
    );
  }

  function mergeFolderBase(name) {
    return String(name || '')
      .replace(
        /\s*[-_.]?\s*(?:s\d{1,2}(?:[\s._-]*e\d{1,4})?|e\d{1,4}|season\s*\d{1,2}|сезон\s*\d{1,2})\s*$/i,
        ''
      )
      .trim();
  }

  // Merge any number of sibling folders/files into one destination folder.
  // The picker offers checkboxes, so several seasons (or loose episodes) can
  // be grouped in a single pass.  The files are flattened into the chosen
  // destination (the current folder or a new one), so no Season NN subfolders
  // are left behind; empty source folders are removed.
  function mergeLibraryFolders(kind, item, token) {
    if (!item || !item.rel) return;
    if (!item.is_dir && item.kind !== 'video') return;
    var parent;
    if (item.parent === undefined || item.parent === null) {
      var parts = String(item.rel).replace(/^\/+|\/+$/g, '').split('/');
      parts.pop();
      parent = parts.join('/');
    } else {
      parent = String(item.parent).replace(/^\/+|\/+$/g, '');
    }
    getApi(
      '/library/browse?type=' + encodeURIComponent(kind) +
        '&path=' + encodeURIComponent(parent),
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось прочитать папки: ' + (err.message || 'сеть'), 5000);
          return;
        }
        var items = (data && data.items) || [];
        var entries = [];
        var currentFound = false;
        for (var i = 0; i < items.length; i++) {
          var other = items[i];
          if (!other || !other.rel) continue;
          if (!other.is_dir && other.kind !== 'video') continue;
          if (other.rel === item.rel) currentFound = true;
          entries.push({
            rel: other.rel,
            name: other.name || other.rel,
            is_dir: Boolean(other.is_dir),
            videos: Number(other.videos) || 0,
            checked: other.rel === item.rel
          });
        }
        if (!currentFound) {
          entries.unshift({
            rel: item.rel,
            name: item.name || item.rel,
            is_dir: Boolean(item.is_dir),
            videos: Number(item.videos) || 0,
            checked: true
          });
        }
        if (entries.length < 2) {
          toast('Рядом нет других папок для объединения', 5000);
          return;
        }

        var checked = {};
        for (var e = 0; e < entries.length; e++) {
          if (entries[e].checked) checked[entries[e].rel] = true;
        }

        var options = [
          {
            title: 'Объединить выбранные',
            subtitle: 'Отметьте папки или серии галочками',
            action: 'done'
          },
          { title: 'Отмена', action: 'cancel' }
        ];
        for (var j = 0; j < entries.length; j++) {
          options.push({
            title: entries[j].name,
            subtitle: entries[j].is_dir
              ? (entries[j].videos ? entries[j].videos + ' видео' : 'папка')
              : 'видеофайл',
            checkbox: true,
            checked: Boolean(checked[entries[j].rel]),
            rel: entries[j].rel
          });
        }
        options.push({
          title: 'Объединить выбранные',
          subtitle: 'Готово',
          action: 'done'
        });

        function closePicker() {
          try { if (window.Lampa && Lampa.Select && Lampa.Select.close) Lampa.Select.close(); } catch (e) {}
        }

        if (!window.Lampa || !Lampa.Select || !Lampa.Select.show) {
          // Fallback for a stripped-down Lampa: keep the old two-item flow.
          var simple = [];
          for (var s = 0; s < entries.length; s++) {
            if (entries[s].rel === item.rel) continue;
            simple.push({
              title: entries[s].name,
              subtitle: entries[s].is_dir ? 'папка' : 'видеофайл',
              rel: entries[s].rel
            });
          }
          if (!simple.length) {
            toast('Рядом нет других папок для объединения', 5000);
            return;
          }
          showSelect('С чем объединить «' + (item.name || item.rel) + '»', simple, function (choice) {
            if (!choice) return;
            finishLibraryMerge(kind, parent, [item.rel, choice.rel], entries, token);
          });
          return;
        }

        Lampa.Select.show({
          title: 'Объединить «' + (item.name || item.rel) + '»',
          items: options,
          nohide: true,
          onCheck: function (element) {
            var rel = element && element.rel;
            if (!rel) return;
            if (element.checked) checked[rel] = true;
            else delete checked[rel];
          },
          onSelect: function (choice) {
            if (!choice || !choice.action) return;
            if (choice.action === 'cancel') {
              closePicker();
              return;
            }
            if (choice.action !== 'done') return;
            var selected = [];
            for (var k = 0; k < entries.length; k++) {
              if (checked[entries[k].rel]) selected.push(entries[k].rel);
            }
            if (selected.length < 2) {
              toast('Отметьте хотя бы две папки или серии', 4000);
              return;
            }
            closePicker();
            setTimeout(function () {
              finishLibraryMergeChoice(kind, parent, selected, entries, token);
            }, 80);
          },
          onBack: function () {}
        });
      }
    );
  }

  function finishLibraryMergeChoice(kind, parent, sources, entries, token) {
    var parentName = parent ? String(parent).split('/').pop() : 'Корень медиатеки';
    showSelect(
      'Куда объединить',
      [
        {
          title: 'В «' + parentName + '»',
          subtitle: 'Файлы лягут прямо в эту папку, без подпапок',
          action: 'here'
        },
        {
          title: 'В новую папку…',
          subtitle: 'Создать общую папку и сложить файлы туда',
          action: 'new'
        }
      ],
      function (choice) {
        if (!choice) return;
        if (choice.action === 'here') {
          gatherLibraryItems(kind, parent, sources, token, function () {
            refreshAfterLibraryChange({ action: 'merge', kind: kind, rel: parent });
          });
          return;
        }
        finishLibraryMerge(kind, parent, sources, entries, token);
      }
    );
  }

  function finishLibraryMerge(kind, parent, sources, entries, token) {
    if (!sources || sources.length < 2) return;
    var names = {};
    for (var n = 0; n < entries.length; n++) names[entries[n].rel] = entries[n];
    var suggested = '';
    var bestLen = -1;
    for (var i = 0; i < sources.length; i++) {
      var entry = names[sources[i]] || {};
      var raw = entry.is_dir
        ? String(entry.name || sources[i])
        : String(entry.name || sources[i]).replace(/\.[^.]+$/, '');
      var base = mergeFolderBase(raw);
      if (base.length > bestLen) {
        bestLen = base.length;
        suggested = base;
      }
    }
    var fallback = kind === 'series' ? 'Все сезоны' : 'Объединено';
    promptText('Название общей папки', suggested || fallback, function (name) {
      name = String(name || '').trim();
      if (!name) return;
      var target = (parent ? parent + '/' : '') + name;
      for (var j = 0; j < sources.length; j++) {
        if (sources[j] === target) {
          toast('Это имя уже занято одной из выбранных папок', 5000);
          return;
        }
      }
      api(
        '/library/mkdir',
        { type: kind, name: name, parent: parent },
        token,
        function (err2) {
          if (err2) {
            toast('Не удалось создать папку: ' + (err2.message || 'ошибка'), 6000);
            return;
          }
          gatherLibraryItems(kind, target, sources, token, function () {
            refreshAfterLibraryChange({ action: 'merge', kind: kind, rel: parent });
          });
        }
      );
    });
  }

  // ------------------------------------------------------------------
  // job action menu
  // ------------------------------------------------------------------

  function jobPaused(job) {
    var value = String((job && job.state) || '') + ' ' + String((job && job.status) || '');
    return /paused|stopped/i.test(value);
  }

  function refreshDownloadsScreen() {
    refreshDownloads();
  }

  function openJobActions(job) {
    if (!job || !job.hash) return;
    var token = getToken();
    if (!token) {
      ensureAuth(function () { openJobActions(job); });
      return;
    }

    var status = String(job.status || '');
    var finished = status === 'done' || status === 'canceled' || status === 'removed';
    var paused = jobPaused(job);
    var items = [{ title: 'Подробнее', action: 'details' }];

    if (!finished) {
      items.push(
        paused
          ? { title: 'Продолжить', subtitle: 'Возобновить скачивание', action: 'resume' }
          : { title: 'Пауза', subtitle: 'Приостановить скачивание', action: 'pause' }
      );
    }
    if (status !== 'canceled') {
      items.push(
        job.media_type === 'series'
          ? { title: 'Сделать фильмом', subtitle: 'Переместить в папку фильмов', action: 'as-movie' }
          : { title: 'Сделать сериалом', subtitle: 'Переместить в папку сериалов', action: 'as-series' }
      );
    }
    if (job.dest) {
      items.push({ title: 'Переместить в папку…', action: 'move' });
    }
    if (!finished) {
      items.push({ title: 'Отменить скачивание', subtitle: 'Удалить торрент и файлы', action: 'cancel' });
    } else {
      items.push({ title: 'Убрать из списка', subtitle: 'Файлы останутся в медиатеке', action: 'remove' });
    }

    showSelect(
      'Скачивание',
      items,
      function (item) {
        if (!item) return;
        if (item.action === 'details') {
          openJobDetails(job);
          return;
        }
        if (item.action === 'pause' || item.action === 'resume') {
          api('/jobs/control', { hash: job.hash, action: item.action }, token, function (err) {
            if (err) {
              toast('Не удалось: ' + (err.message || 'ошибка'), 5000);
              return;
            }
            toast(item.action === 'pause' ? 'Скачивание на паузе' : 'Скачивание продолжено', 3000);
            refreshDownloads();
          });
          return;
        }
        if (item.action === 'cancel') {
          showConfirm(
            'Отменить скачивание',
            job.title || job.qbt_name || '',
            'Да, отменить',
            function () {
              api('/jobs/control', { hash: job.hash, action: 'cancel' }, token, function (err) {
                if (err) {
                  toast('Не удалось отменить: ' + (err.message || 'ошибка'), 5000);
                  return;
                }
                toast('Скачивание отменено', 4000);
                refreshDownloads();
              });
            }
          );
          return;
        }
        if (item.action === 'remove') {
          api('/jobs/control', { hash: job.hash, action: 'remove' }, token, function (err) {
            if (err) {
              toast('Не удалось убрать: ' + (err.message || 'ошибка'), 5000);
              return;
            }
            toast('Убрано из списка', 3000);
            refreshDownloads();
          });
          return;
        }
        if (item.action === 'as-movie' || item.action === 'as-series') {
          var type = item.action === 'as-movie' ? 'movie' : 'series';
          var label = type === 'movie' ? 'фильмом' : 'сериалом';
          showConfirm(
            'Сделать ' + label,
            'Файлы будут перемещены в папку ' + (type === 'movie' ? 'фильмов' : 'сериалов') + '.',
            'Сделать ' + label,
            function () {
              api('/jobs/type', { hash: job.hash, media_type: type }, token, function (err) {
                if (err) {
                  toast('Не удалось: ' + (err.message || 'ошибка'), 6000);
                  return;
                }
                toast('Готово: теперь это ' + label, 4000);
                refreshDownloads();
              });
            }
          );
          return;
        }
        if (item.action === 'move') {
          var kind = libraryKindOfJob(job);
          var sourceRel = jobRelFolder(job, kind);
          var sourceParent = sourceRel ? libraryFolderParent(sourceRel) : '';
          chooseLibraryFolder(kind, sourceRel, function (folder) {
            function runMove(mode) {
              api(
                '/jobs/move',
                { hash: job.hash, target_folder: folder, mode: mode },
                token,
                function (err, data) {
                  if (err) {
                    toast('Не удалось переместить: ' + (err.message || 'ошибка'), 6000);
                    return;
                  }
                  var moved = Number(data && data.result && data.result.moved) || 0;
                  toast(mode === 'contents' && moved ? ('Перенесено файлов: ' + moved) : 'Перемещено', 3000);
                  refreshDownloads();
                }
              );
            }
            if (!sourceRel) {
              runMove('folder');
              return;
            }
            chooseMoveMode(folder, true, sourceParent, runMove);
          });
        }
      }
    );
  }

  function DownloadsComponent(object) {
    var scroll = new Lampa.Scroll({ mask: true, over: true, step: 220 });
    var html = $('<div class="media-downloads"></div>');
    var head = $('<div class="media-downloads__head"></div>');
    var title = $('<div class="media-downloads__title">Скачивания</div>');
    var hint = $('<div class="media-downloads__hint">обновление каждые 5 с</div>');
    var list = $('<div class="media-dl-list"></div>');
    var jobs = [];
    var last = null;
    var selectedHash = '';
    var timer = null;
    var loading = false;

    head.append(title).append(hint);
    scroll.append(list);
    scroll.minus(head[0]);
    html.append(head).append(scroll.render());

    function setHint(text) {
      hint.text(text);
    }

    function isActiveScreen() {
      try {
        var active = Lampa.Activity.active();
        return !!(active && active.component === DOWNLOADS_COMPONENT);
      } catch (e) {
        return false;
      }
    }

    function focusTarget(target) {
      if (!target) return;
      var element = target.jquery ? target[0] : target;
      if (!element) return;
      last = element;
      try { Lampa.Controller.focus(element); } catch (e) {}
      try { scroll.update($(element)); } catch (e) {}
    }

    function moveFocus(delta) {
      var items = list.find('.media-dl-item');
      if (!items.length) return;
      var current = last ? items.index(last) : -1;
      if (current < 0) current = 0;
      var next = current + delta;
      if (next < 0) {
        try { Lampa.Controller.toggle('head'); } catch (e) {}
        return;
      }
      if (next >= items.length) return;
      focusTarget(items.get(next));
    }

    function renderAuthNeeded() {
      list.empty();
      jobs = [];
      selectedHash = '';
      var box = $('<div class="media-dl-empty"></div>');
      box.append($('<div class="media-dl-empty__title"></div>').text('Нужен PIN'));
      box.append($('<div class="media-dl-empty__text"></div>').text('Введите PIN для скачивания, чтобы увидеть очередь и прогресс.'));
      var button = $('<div class="button selector media-dl-auth">Ввести PIN</div>');
      button.on('hover:enter', function () {
        ensureAuth(function () { load(); });
      });
      box.append(button);
      list.append(box);
      last = button[0];
      setHint('доступ по PIN');
      if (isActiveScreen() && controllerName() === 'content') focusTarget(button[0]);
    }

    function renderEmpty() {
      list.empty();
      var box = $('<div class="media-dl-empty"></div>');
      box.append($('<div class="media-dl-empty__title"></div>').text('Скачиваний пока нет'));
      box.append($('<div class="media-dl-empty__text"></div>').text('Нажмите «Скачать» в плеере — фильм или серия появятся здесь.'));
      list.append(box);
      last = null;
      selectedHash = '';
      setHint('обновление каждые 5 с');
    }

    function buildItem(job) {
      var info = mediaJobState(job);
      var progress = mediaJobProgress(job);
      var item = $('<div class="media-dl-item selector"></div>').attr('data-hash', job.hash || '');
      var top = $('<div class="media-dl-item__top"></div>');
      var name = job.title || job.qbt_name || 'Без названия';
      if (job.year && String(name).indexOf('(' + job.year + ')') < 0) name += ' (' + job.year + ')';
      top.append($('<div class="media-dl-item__title"></div>').text(name));
      top.append($('<div class="media-dl-item__badge"></div>').addClass(info.cls).text(info.label));
      item.append(top);

      var bar = $('<div class="media-dl-item__bar"></div>');
      var fill = $('<div class="media-dl-item__fill"></div>').addClass(info.cls);
      fill.css('width', progress.toFixed(1) + '%');
      bar.append(fill);
      item.append(bar);

      var meta = $('<div class="media-dl-item__meta"></div>');
      var parts = [progress.toFixed(1) + '%'];
      if (job.size) parts.push(mediaBytes(job.downloaded || 0) + ' / ' + mediaBytes(job.size));
      if (job.dlspeed > 0) parts.push(mediaSpeed(job.dlspeed));
      if (job.eta && job.eta < 8640000) parts.push('осталось ' + mediaEta(job.eta));
      if (typeof job.seeds === 'number' && job.seeds > 0) parts.push(job.seeds + ' сид');
      if (job.updated_at) parts.push(mediaRelative(job.updated_at));
      for (var i = 0; i < parts.length; i++) meta.append($('<span></span>').text(parts[i]));
      item.append(meta);

      item.append($('<div class="media-dl-item__path"></div>').text(mediaJobKind(job)));
      if (job.dest) item.append($('<div class="media-dl-item__path"></div>').text(job.dest));

      item.on('hover:focus', function () {
        last = this;
        selectedHash = job.hash || '';
        try { scroll.update($(this)); } catch (e) {}
      });
      item.on('hover:enter', function () {
        selectedHash = job.hash || '';
        openJobActions(job);
      });
      return item;
    }

    function renderJobs() {
      list.empty();
      if (!jobs.length) {
        renderEmpty();
        return;
      }
      for (var i = 0; i < jobs.length; i++) list.append(buildItem(jobs[i]));
      var target = null;
      if (selectedHash) {
        target = list.find('.media-dl-item[data-hash="' + selectedHash + '"]')[0] || null;
      }
      if (!target) target = list.find('.media-dl-item')[0] || null;
      if (target) {
        last = target;
        if (isActiveScreen() && controllerName() === 'content') focusTarget(target);
      }
      setHint('обновлено ' + new Date().toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit', second: '2-digit' }) + ' · каждые 5 с');
    }

    function load() {
      if (loading) return;
      var token = getToken();
      if (!token) {
        renderAuthNeeded();
        return;
      }
      loading = true;
      setHint('обновление…');
      getApi('/jobs', token, function (err, data) {
        loading = false;
        if (err) {
          if (err.status === 401) {
            clearToken();
            renderAuthNeeded();
            return;
          }
          setHint('не удалось обновить: ' + (err.message || 'сеть'));
          return;
        }
        jobs = (data && data.jobs) || [];
        renderJobs();
      });
    }

    function stopTimer() {
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
    }

    function startTimer() {
      stopTimer();
      load();
      timer = setInterval(load, 5000);
    }

    this.create = function () {
      injectDownloadsStyle();
      try { scroll.minus(head[0]); } catch (e) {}
      this.activity.loader(false);
      this.activity.toggle();
      try { Lampa.Layer.update(); } catch (e) {}
      return this.render();
    };

    this.resize = function () {
      try { scroll.minus(head[0]); } catch (e) {}
      try { Lampa.Layer.update(); } catch (e) {}
    };

    this.render = function () {
      return html;
    };

    this.start = function () {
      Lampa.Controller.add('content', {
        link: this,
        toggle: function () {
          try { Lampa.Controller.collectionSet(scroll.render()); } catch (e) {}
          try { Lampa.Controller.collectionFocus(last || false, scroll.render()); } catch (e) {}
        },
        left: function () {
          Lampa.Controller.toggle('menu');
        },
        right: function () {
          moveFocus(1);
        },
        up: function () {
          if (!last || list.find('.media-dl-item').index(last) <= 0) Lampa.Controller.toggle('head');
          else moveFocus(-1);
        },
        down: function () {
          moveFocus(1);
        },
        back: function () {
          Lampa.Activity.backward();
        }
      });
      Lampa.Controller.toggle('content');
      try { scroll.minus(head[0]); } catch (e) {}
      try { Lampa.Layer.update(); } catch (e) {}
      downloadsReload = load;
      startTimer();
    };

    this.pause = function () {
      stopTimer();
    };

    this.stop = function () {
      stopTimer();
    };

    this.destroy = function () {
      stopTimer();
      if (downloadsReload === load) downloadsReload = null;
      try { scroll.destroy(); } catch (e) {}
      html.remove();
    };
  }

  function registerDownloadsComponent() {
    if (!window.Lampa || !Lampa.Component) return;
    try {
      if (Lampa.Component.get && Lampa.Component.get(DOWNLOADS_COMPONENT)) return;
      Lampa.Component.add(DOWNLOADS_COMPONENT, DownloadsComponent);
    } catch (e) {}
  }

  // ------------------------------------------------------------------
  // library screen
  // ------------------------------------------------------------------

  var LIBRARY_COMPONENT = 'media_library';
  var BROWSE_COMPONENT = 'media_library_browse';
  var LOCAL_FULL_SOURCE = 'media_local';
  var libraryReload = null;
  var browseReload = null;
  var browseNavigate = null;
  var browseRequest = null;
  var librarySectionsCache = { movies: [], series: [] };
  var libraryWatch = { movies: {}, series: {} };
  var localFullBound = false;

  function libraryWatchEntry(kind, item) {
    // A user folder is a container; progress of nested titles belongs to
    // those titles, not to the folder tile.
    if (item && item.collection) return null;
    var bucket = (libraryWatch && libraryWatch[kind]) || {};
    return (item && bucket[item.rel]) || null;
  }

  function libraryWatchLabel(entry) {
    if (!entry) return '';
    var percent = Math.round(Number(entry.percent) || 0);
    var episode = entry.season && entry.episode
      ? 'S' + pad(Number(entry.season)) + 'E' + pad(Number(entry.episode))
      : '';
    if (percent >= 90) return episode ? episode + ' · просмотрено' : 'просмотрено';
    if (episode) {
      return episode + (percent > 0 ? ' · ' + percent + '%' : '');
    }
    return percent > 0 ? percent + '%' : '';
  }

  function mkdirLibraryFolder(kind, parent, name, callback) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { mkdirLibraryFolder(kind, parent, name, callback); });
      return;
    }
    name = String(name || '').trim();
    if (!name) return;
    api(
      '/library/mkdir',
      { type: kind, name: name, parent: parent || '' },
      token,
      function (err) {
        if (err) {
          toast('Не удалось создать папку: ' + (err.message || 'ошибка'), 6000);
          return;
        }
        toast('Папка создана', 3000);
        if (typeof callback === 'function') callback(name);
        else refreshAfterLibraryChange({ action: 'mkdir', kind: kind, rel: parent || '' });
      }
    );
  }

  function createLibraryFolder(kind, parent, callback) {
    promptText('Название папки', '', function (name) {
      mkdirLibraryFolder(kind, parent, name, callback);
    });
  }

  function refreshLibrary() {
    if (typeof libraryReload === 'function') {
      try { libraryReload(); } catch (e) {}
    }
  }

  function refreshBrowse() {
    if (typeof browseReload === 'function') {
      try { browseReload(); } catch (e) {}
    }
  }

  function refreshAfterLibraryChange(change) {
    change = change || {};
    // A removed/renamed file invalidates every cached match and season list.
    // Without this the card keeps offering a file that no longer exists.
    localMatchCache = {};
    localSeasonsCache = {};
    librarySectionsCache = { movies: [], series: [] };
    if (change.kind && change.rel) {
      if (change.action === 'delete' ||
          change.action === 'move' ||
          change.action === 'rename' ||
          change.action === 'retype') {
        localHistoryForget(change.kind, change.rel);
        state.localEpisode = null;
        state.localEpisodeCard = null;
      }
    }
    refreshLibrary();
    refreshBrowse();
    refreshDownloads();
  }

  function startRenameFlow(kind, item) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { startRenameFlow(kind, item); });
      return;
    }
    getApi('/library/formats?type=' + encodeURIComponent(kind), token, function (err, data) {
      if (err) {
        toast('Не удалось получить форматы: ' + (err.message || 'сеть'), 5000);
        return;
      }
      var presets = (data && data.presets) || [];
      var options = [];
      for (var i = 0; i < presets.length; i++) {
        options.push({
          title: presets[i].title,
          subtitle: presets[i].template,
          naming: presets[i].template,
          action: 'preset'
        });
      }
      options.push({
        title: 'Свой шаблон…',
        subtitle: '{title} {year} {season} {episode} {episode_title} {quality} {ext}',
        action: 'custom'
      });
      showSelect(
        'Формат переименования',
        options,
        function (choice) {
          if (!choice) return;
          if (choice.action === 'custom') {
            var base = presets.length ? presets[0].template : '';
            promptText('Шаблон переименования', base, function (template) {
              previewRename(kind, item, template, token);
            });
            return;
          }
          previewRename(kind, item, choice.naming, token);
        }
      );
    });
  }

  function previewRename(kind, item, template, token) {
    toast('Готовлю предпросмотр…', 1500);
    api(
      '/library/rename_media',
      { type: kind, name: item.rel, template: template, dry_run: true },
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось: ' + (err.message || 'ошибка'), 7000);
          return;
        }
        showRenamePreview(kind, item, template, (data && data.result) || {});
      },
      60000
    );
  }

  function showRenamePreview(kind, item, template, result) {
    var modal = $('<div class="media-rename"></div>');
    var files = result.files || [];
    modal.append(
      $('<div class="media-rename__summary"></div>').text(
        'Файлов: ' + files.length + ' · конфликтов: ' + (result.conflicts || 0)
      )
    );

    var list = $('<div class="media-rename__list"></div>');
    var limit = Math.min(files.length, 12);
    for (var i = 0; i < limit; i++) {
      var file = files[i];
      var row = $('<div class="media-rename__row"></div>');
      if (file.conflict) row.addClass('conflict');
      row.append($('<div class="media-rename__from"></div>').text(file.from));
      row.append($('<div class="media-rename__arrow"></div>').text('→'));
      row.append($('<div class="media-rename__to"></div>').text(file.to));
      list.append(row);
    }
    if (files.length > limit) {
      list.append(
        $('<div class="media-rename__note"></div>').text('…и ещё ' + (files.length - limit))
      );
    }
    modal.append(list);
    modal.append($('<div class="media-rename__note"></div>').text('Шаблон: ' + template));
    if (result.conflicts) {
      modal.append(
        $('<div class="media-rename__warn"></div>').text(
          'Некоторые файлы уже существуют — переименование остановится, ничего не будет перезаписано.'
        )
      );
    }

    Lampa.Modal.open({
      title: 'Переименование',
      html: modal,
      size: 'large',
      buttons: [
        {
          name: 'Применить',
          onSelect: function () {
            Lampa.Modal.close();
            try { Lampa.Controller.toggle('content'); } catch (e) {}
            applyRename(kind, item, template, result.conflicts || 0);
          }
        },
        {
          name: 'Отмена',
          onSelect: function () {
            Lampa.Modal.close();
            try { Lampa.Controller.toggle('content'); } catch (e) {}
          }
        }
      ],
      onBack: function () {
        Lampa.Modal.close();
        try { Lampa.Controller.toggle('content'); } catch (e) {}
      }
    });
  }

  function applyRename(kind, item, template, conflicts) {
    if (conflicts) {
      toast('Есть конфликты — переименование отменено', 6000);
      return;
    }
    var token = getToken();
    if (!token) {
      ensureAuth(function () { applyRename(kind, item, template, conflicts); });
      return;
    }
    toast('Переименовываю…', 4000);
    api(
      '/library/rename_media',
      { type: kind, name: item.rel, template: template, dry_run: false },
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось: ' + (err.message || 'ошибка'), 7000);
          return;
        }
        var moved = (data && data.result && data.result.moved) || 0;
        toast('Переименовано файлов: ' + moved, 5000);
        refreshLibrary();
      },
      120000
    );
  }

  function libraryNameParts(text) {
    var raw = String(text || '');
    var tmdb = (raw.match(/\[tmdbid-(\d+)\]/i) || [])[1] || '';
    var imdb = (raw.match(/\[imdbid-(tt\d+)\]/i) || [])[1] || '';
    var yearMatch = raw.match(/\((?:19|20)\d{2}\)/);
    var year = yearMatch ? yearMatch[0].replace(/\D/g, '') : '';
    var title = raw
      .replace(/\s*\[(?:tmdb|imdb)id-[^\]]*\]/ig, '')
      .replace(/\s*\(\s*(?:19|20)\d{2}\s*\)\s*$/, '')
      .trim();
    return { title: title, year: year, tmdbid: tmdb, imdbid: imdb };
  }

  function librarySeriesCard(kind, rel) {
    var top = String(rel || '').split('/')[0] || '';
    var parts = libraryNameParts(top);
    return {
      title: parts.title,
      name: parts.title,
      original_title: parts.title,
      original_name: parts.title,
      first_air_date: parts.year ? parts.year + '-01-01' : '',
      release_date: parts.year ? parts.year + '-01-01' : '',
      media_type: 'tv'
    };
  }

  function librarySeasonNumber(kind, item) {
    if (kind !== 'series' || !item) return 0;
    var number = parseInt(item.season, 10);
    if (number > 0) return number;
    var parts = String(item.rel || item.name || '').split('/');
    for (var i = parts.length - 1; i >= 0; i--) {
      var match = parts[i].match(/^(?:season|сезон)\s*(\d+)/i);
      if (match) return parseInt(match[1], 10);
    }
    return 0;
  }

  // Local playback uses our own player instead of Lampa's player.  It
  // gives direct play for compatible MP4/WebM files, copy-mode HLS for HEVC
  // the browser can decode, and a seek-aware software transcode otherwise.
  // The player is mounted in the Lampa page, so Lampa's hls.js timeouts and
  // its "Cannot redefine property: enabled" bug never touch it.
  function libraryPlayerUrl(kind, videoRel, token, start) {
    return API_BASE + '/player?type=' + encodeURIComponent(kind) +
      '&name=' + encodeURIComponent(videoRel) +
      '&token=' + encodeURIComponent(token) +
      (start > 0 ? '&start=' + encodeURIComponent(Math.floor(start)) : '');
  }

  function closePlayerOverlay() {
    try { localProgressStop(); } catch (e) {}
    var overlay = document.querySelector('.media-dl-player-overlay');
    if (overlay) {
      var host = overlay.querySelector('.media-dl-player-host');
      if (host) {
        try {
          if (host.__mediaDlPlayer && host.__mediaDlPlayer.teardown) host.__mediaDlPlayer.teardown();
        } catch (e) {}
      }
      try {
        if (window.__mediaPlayer && window.__mediaPlayer.teardown) window.__mediaPlayer.teardown();
      } catch (e) {}
      if (overlay.parentNode) overlay.parentNode.removeChild(overlay);
    }
    window.__mediaPlayerEmbed = null;
    window.__mediaPlayer = null;
    try { Lampa.Controller.toggle('content'); } catch (e) {}
  }

  // A small status box shown while a local card is being opened.  Lampa's
  // own loader is not visible for custom sources, so without this the user
  // sees a frozen screen for several seconds.
  //
  // For local playback this box must stay until Lampa's player has really
  // started: probing, choosing an audio track and starting ffmpeg can take
  // much longer than the old 10-second timer, and hiding it early looked
  // like a frozen screen.  The caller passes untilPlayer: true and the
  // player listener hides the box on 'start'/'error'.
  function showEntryStatus(text, options) {
    injectPlayerStyle();
    hideEntryStatus();
    var el = $(
      '<div class="media-dl-entry-status">' +
        '<div class="media-dl-entry-ring"></div>' +
        '<div class="media-dl-entry-text"></div>' +
      '</div>'
    );
    el.find('.media-dl-entry-text').text(text || 'Загрузка…');
    $('body').append(el);
    window.__mediaDlEntryStatus = el;
    window.__mediaDlEntryWaitPlayer = Boolean(options && options.untilPlayer);
    if (window.__mediaDlEntryWaitPlayer) {
      // Safety net only.  A live 'start' event normally removes the box; a
      // five-minute limit prevents a permanent overlay if Lampa never emits
      // it (for example, the player failed before opening).
      window.__mediaDlEntryTimer = setTimeout(hideEntryStatus, 300000);
    } else {
      window.__mediaDlEntryTimer = setTimeout(hideEntryStatus, 15000);
    }
  }

  function hideEntryStatus() {
    clearTimeout(window.__mediaDlEntryTimer);
    window.__mediaDlEntryTimer = null;
    window.__mediaDlEntryWaitPlayer = false;
    var el = window.__mediaDlEntryStatus;
    if (el && el.length) el.remove();
    window.__mediaDlEntryStatus = null;
  }

  function installEntryStatusHooks() {
    if (!window.Lampa || !Lampa.Player || !Lampa.Player.listener) return;
    var listener = Lampa.Player.listener;
    if (listener.__mediaEntryStatusHooks) return;
    listener.__mediaEntryStatusHooks = true;
    var finish = function () { hideEntryStatus(); };
    listener.follow('start', finish);
    listener.follow('error', finish);
    listener.follow('destroy', finish);
  }

  function stopLampaPlayer() {
    // Local playback runs in our own player.  Any Lampa player that is still
    // running (a torrent, a trailer, a previous source) keeps playing audio
    // behind the overlay, which looks like "sound only, no player".
    try {
      var playerVideo = window.Lampa && Lampa.PlayerVideo && Lampa.PlayerVideo.video
        ? Lampa.PlayerVideo.video() : null;
      if (playerVideo) {
        try { playerVideo.pause(); } catch (e) {}
        try { playerVideo.removeAttribute('src'); playerVideo.load(); } catch (e) {}
      }
    } catch (e) {}
    try {
      if (window.Lampa && Lampa.Player && Lampa.Player.opened && Lampa.Player.opened()) {
        Lampa.Player.close();
      }
    } catch (e) {}
  }

  var playerHtmlCache = '';

  function fetchPlayerHtml(callback) {
    fetch(API_BASE + '/player', { cache: 'no-cache' })
      .then(function (response) {
        if (!response.ok) throw new Error('HTTP ' + response.status);
        return response.text();
      })
      .then(function (html) {
        playerHtmlCache = html;
        callback(null, html);
      })
      .catch(function (error) {
        // A cached copy still works when the API is restarting.
        if (playerHtmlCache) callback(null, playerHtmlCache);
        else callback(error);
      });
  }

  function playerEmbedParts(html) {
    var doc = new DOMParser().parseFromString(html, 'text/html');
    var styles = '';
    var styleNodes = doc.querySelectorAll('style');
    for (var i = 0; i < styleNodes.length; i++) styles += styleNodes[i].textContent + '\n';
    var scripts = '';
    var scriptNodes = doc.querySelectorAll('script');
    for (var j = 0; j < scriptNodes.length; j++) {
      if (!scriptNodes[j].getAttribute('src')) scripts += scriptNodes[j].textContent + '\n';
    }
    var app = doc.getElementById('app');
    return { style: styles, app: app ? app.outerHTML : '', script: scripts };
  }

  function showPlayerError(loading, text) {
    loading.addClass('hide');
    var overlay = loading.parent();
    if (!overlay.length) return;
    var box = $('<div class="media-dl-player-error"></div>');
    box.append($('<div></div>').text(text));
    var button = $('<button type="button">Закрыть</button>');
    button.on('click', function () { closePlayerOverlay(); });
    box.append(button);
    overlay.append(box);
  }

  // Lampa Desktop runs in Electron.  Cross-origin iframes play audio but the
  // video surface is not painted there, which looked like "sound only, no
  // player".  Render the player directly in the Lampa page instead: fetch the
  // player page, mount its markup in a Shadow DOM root and run its script.
  function openPlayerOverlay(url, progress) {
    injectPlayerStyle();
    closePlayerOverlay();
    stopLampaPlayer();
    var query = url.indexOf('?') >= 0 ? url.slice(url.indexOf('?') + 1) : '';
    var overlay = $('<div class="media-dl-player-overlay"></div>');
    var loading = $(
      '<div class="media-dl-player-loading">' +
        '<div class="media-dl-entry-ring"></div>' +
        '<div>Открываю локальный плеер…</div>' +
      '</div>'
    );
    var host = document.createElement('div');
    host.className = 'media-dl-player-host';
    host.tabIndex = -1;
    overlay.append(host);
    overlay.append(loading);

    var close = $('<div class="media-dl-player-close" title="Закрыть">×</div>');
    close.on('click', function (event) {
      event.stopPropagation();
      closePlayerOverlay();
    });
    overlay.append(close);

    $('body').append(overlay);
    try { host.focus(); } catch (e) {}

    fetchPlayerHtml(function (error, html) {
      // The overlay may have been closed while the HTML was loading.
      if (!host.isConnected) return;
      if (error) {
        showPlayerError(loading, 'Не удалось открыть плеер: ' + (error.message || error));
        return;
      }
      try {
        var parts = playerEmbedParts(html);
        if (!parts.app || !parts.script) throw new Error('player.html повреждён');
        var shadow = host.attachShadow({ mode: 'open' });
        var styleEl = document.createElement('style');
        styleEl.textContent = parts.style;
        shadow.appendChild(styleEl);
        var holder = document.createElement('div');
        holder.innerHTML = parts.app;
        shadow.appendChild(holder);

        window.__mediaPlayerEmbed = {
          root: shadow,
          query: query ? '?' + query : '',
          apiBase: API_BASE,
          hlsUrl: API_BASE + '/hls.js',
          fullscreenEl: host,
          eventTarget: document,
          closeHook: closePlayerOverlay,
          readyHook: function () {
            if (progress) localProgressBegin(progress);
          }
        };
        // Indirect eval runs in the page's global scope, but player.html
        // wraps everything in an IIFE, so nothing leaks into Lampa.
        (0, eval)(parts.script);
        host.__mediaDlPlayer = window.__mediaPlayer;
        loading.addClass('hide');
        try { host.focus(); } catch (e) {}
      } catch (err) {
        showPlayerError(loading, 'Не удалось запустить плеер: ' + (err.message || err));
      }
    });
  }

  function openLibraryPlayer(kind, item, videoRel, subtitles, token, useHls) {
    var explicit = parseInt((item && (item.start || item.resume)) || 0, 10) || 0;
    var seriesRel = String((item && (item.series_rel || item.parent || item.rel)) || '');
    localProgressGet(kind, videoRel, function (progress) {
      var start = explicit;
      if (!start && progress && progress.resume && Number(progress.time) > 5) {
        start = Math.floor(Number(progress.time));
      }
      var context = {
        kind: kind === 'series' ? 'series' : 'movies',
        rel: videoRel,
        series: seriesRel,
        season: Number(item && item.season) || 0,
        episode: Number(item && item.episode) || 0,
        id: String((item && item.tmdbid) || '').replace(/\D/g, ''),
        title: String((item && (item.title || item.name)) || '')
      };
      openPlayerOverlay(libraryPlayerUrl(kind, videoRel, token, start), context);
    });
  }

  function playLibraryItem(kind, item, token) {
    if (!item) return;
    if (!token) {
      ensureAuth(function () { playLibraryItem(kind, item); });
      return;
    }
    var videoRel = item.kind === 'video' ? item.rel : (item.play_rel || '');
    if (!videoRel) {
      toast('В этой папке нет одного видеофайла', 5000);
      return;
    }
    openLibraryPlayer(kind, item, videoRel, item.subtitles || [], token, false);
  }

  // ------------------------------------------------------------------
  // native Lampa playback for local files
  //
  // Lampa's own player already knows how to show a title, a poster, audio
  // tracks, subtitles and a resume prompt.  Local files are fed into it
  // instead of a separate player page: the server exposes a full-duration
  // VOD HLS playlist, so seeking is a fragment request and the timeline is
  // the real duration of the file.
  // ------------------------------------------------------------------

  var localSeasonsCache = {};
  var localPlayback = {
    kind: 'movies',
    rel: '',
    token: '',
    url: '',
    card: null,
    audioIndex: null,
    audio: [],
    subtitles: [],
    sidecars: [],
    subtitleKey: '',
    activeSubtitleKey: '',
    subtitleLabel: '',
    subtitleSession: 0,
    localActive: false,
    voiceovers: null,
    quality: null,
    direct: false,
    originalDirect: false,
    width: null,
    sourceWidth: 0,
    sourceHeight: 0,
    maxWidth: 0,
    switching: false
  };
  // Kept in sync with MEDIA_TRANSCODE_WIDTH on the server; /probe also
  // reports the real value, this is only a fallback.
  var LOCAL_MAX_WIDTH = 1920;

  // Remember which subtitle track was chosen for a title so the next episode
  // uses the same language even when the sidecar filename or the embedded
  // stream index changes.  This is deliberately separate from Lampa's own
  // torrent memo: local playback has no torrent hash to key it by.
  var LOCAL_SUBTITLE_MEMORY_KEY = 'media_dl_subtitle_memory_v1';
  var localSubtitleMemory = {};
  var localSubtitleMemoryLoaded = false;

  function localSubtitleMemoryLoad() {
    if (localSubtitleMemoryLoaded) return;
    localSubtitleMemoryLoaded = true;
    try {
      var raw = localStorage.getItem(LOCAL_SUBTITLE_MEMORY_KEY);
      var parsed = raw ? JSON.parse(raw) : null;
      if (parsed && typeof parsed === 'object') localSubtitleMemory = parsed;
    } catch (e) {}
  }

  function localSubtitleMemorySave() {
    try {
      localStorage.setItem(LOCAL_SUBTITLE_MEMORY_KEY, JSON.stringify(localSubtitleMemory));
    } catch (e) {}
  }

  function localSubtitleMemoryKey(kind, meta, source) {
    var card = (meta && meta.card) || {};
    var title = card.title || card.name ||
      (meta && (meta.fname || meta.title)) || '';
    var key = normalizeText(title);
    if (!key) key = String((source && source.rel) || (meta && meta.fname) || '');
    return String(kind || 'movies') + '|' + key;
  }

  function localSubtitleLanguage(sub) {
    var text = String(
      (sub && (sub.lang || sub.language || sub.label || sub.name || sub.title)) || ''
    );
    return languageCodeFromText(text);
  }

  function localSubtitleLooksForeign(sub) {
    var lang = localSubtitleLanguage(sub);
    return Boolean(lang) && lang !== 'ru' && lang !== 'uk';
  }

  // Return the track that should be selected when a local file starts.  The
  // language chosen in the autoplay settings wins; a remembered track is used
  // when its language matches (or when the setting is automatic).  Russian
  // and Ukrainian remain the fallback, then Lampa's own subtitle setting.  An
  // untagged single sidecar is treated as the file's own subtitle.
  function localPickSubtitle(list, card) {
    if (!list || !list.length) return -1;
    card = card || localPlayback.card || null;
    var prefs = autoplayPrefsFor(card);
    var pref = String(prefs.subtitles || 'ru');
    if (pref === 'none') return -2;

    localSubtitleMemoryLoad();
    var remembered = localPlayback.subtitleKey
      ? localSubtitleMemory[localPlayback.subtitleKey] : null;
    var rememberedLabel = remembered && remembered.label
      ? normalizeText(remembered.label) : '';
    var i;
    var rememberedIndex = -1;
    if (rememberedLabel) {
      for (i = 0; i < list.length; i++) {
        if (normalizeText(list[i] && list[i].label) !== rememberedLabel) continue;
        if (list[i] && list[i].forced) {
          // An old build auto-selected a signs/forced track and remembered
          // it.  Do not keep doing that while a full track exists.
          var hasFull = false;
          for (var j = 0; j < list.length; j++) {
            if (!(list[j] && list[j].forced)) { hasFull = true; break; }
          }
          if (hasFull) break;
        }
        rememberedIndex = i;
        break;
      }
    }

    var want = '';
    if (pref === 'original') want = originalLanguageOf(card);
    else if (pref !== 'auto' && pref !== 'any') want = pref;

    // A remembered manual choice is kept only while it does not contradict an
    // explicit language preference.
    if (rememberedIndex >= 0) {
      if (pref === 'auto' || pref === 'any') return rememberedIndex;
      var rememberedLang = localSubtitleLanguage(list[rememberedIndex]);
      if (!want || !rememberedLang || rememberedLang === want) return rememberedIndex;
    }

    var byLang = {};
    var firstRu = -1;
    var firstUk = -1;
    var firstUntagged = -1;
    var firstForced = -1;
    var firstText = -1;
    var firstForeign = -1;
    for (i = 0; i < list.length; i++) {
      if (list[i] && list[i].forced) {
        if (firstForced < 0) firstForced = i;
        continue;
      }
      if (firstText < 0) firstText = i;
      var lang = localSubtitleLanguage(list[i]);
      if (lang) {
        if (byLang[lang] === undefined) byLang[lang] = i;
        if (lang !== 'ru' && lang !== 'uk' && firstForeign < 0) firstForeign = i;
      } else if (firstUntagged < 0) {
        firstUntagged = i;
      }
      if (lang === 'ru' && firstRu < 0) firstRu = i;
      else if (lang === 'uk' && firstUk < 0) firstUk = i;
    }

    if (want && byLang[want] !== undefined) return byLang[want];
    // Original track with an unknown language: the first non-Russian full
    // track is the closest available match.
    if (pref === 'original' && !want && firstForeign >= 0) return firstForeign;

    if (pref === 'any') {
      if (firstText >= 0) return firstText;
      return firstForced >= 0 ? firstForced : -1;
    }

    if (pref === 'auto') {
      var start = false;
      try { start = Boolean(Lampa.Storage.field('subtitles_start')); } catch (e) {}
      if (!start) return -1;
      var code = 'ru';
      try { code = Lampa.Storage.field('subtitles_lang') || 'auto'; } catch (e) {}
      if (code === 'auto') {
        try { code = Lampa.Storage.get('language', 'ru'); } catch (e) {}
      }
      code = normalizeLanguageCode(code) || String(code || '').toLowerCase().slice(0, 2);
      if (byLang[code] !== undefined) return byLang[code];
      if (code === 'ru') return firstRu;
      if (code === 'uk') return firstUk;
      return firstUntagged >= 0 ? firstUntagged : (firstText >= 0 ? firstText : -1);
    }

    if (firstRu >= 0) return firstRu;
    if (firstUk >= 0) return firstUk;
    if (firstText < 0) {
      // Only forced tracks: better than showing nothing at all, but do not
      // auto-enable an English signs track for a Russian viewer.
      if (firstForced >= 0 && !localSubtitleLooksForeign(list[firstForced])) {
        return firstForced;
      }
      return -1;
    }
    if (list.length === 1 && firstUntagged === 0 && !localSubtitleLooksForeign(list[0])) {
      return 0;
    }
    return firstUntagged >= 0 ? firstUntagged : -1;
  }

  function localUnhideSubtitleCue() {
    try {
      Lampa.PlayerVideo.render().find('.player-video__subtitles').removeClass('hide');
    } catch (e) {}
  }

  function localSubtitlesInstalled(subs, expected) {
    if (!subs || !subs.length || !expected || !expected.length) return false;
    if (subs.length !== expected.length) return false;
    for (var i = 0; i < subs.length; i++) {
      if (String(subs[i] && subs[i].url) !== String(expected[i] && expected[i].url)) {
        return false;
      }
    }
    return true;
  }

  function localDisableSubtitles() {
    try {
      var video = Lampa.PlayerVideo.video();
      var subs = video && video.customSubs;
      for (var i = 0; subs && i < subs.length; i++) {
        subs[i].mode = 'disabled';
        subs[i].selected = false;
      }
      Lampa.PlayerVideo.render().find('.player-video__subtitles').addClass('hide');
    } catch (e) {}
  }

  function localAutoSelectSubtitle(list, expected) {
    if (!list || !list.length) return;
    expected = expected || list;
    var target = localPickSubtitle(list, localPlayback.card);
    if (target === -2) {
      localDisableSubtitles();
      return;
    }
    if (target < 0) return;
    var tries = 0;
    function attempt() {
      tries++;
      var video = null;
      try { video = Lampa.PlayerVideo.video(); } catch (e) {}
      var subs = video && video.customSubs;
      // Wait for Lampa to install *this* list.  During a playlist switch the
      // old episode's customSubs are still attached for a moment; selecting
      // an index there would be lost when the new list replaces them.
      if (subs && subs.length && localSubtitlesInstalled(subs, expected)) {
        // A track already selected by Lampa or by the user wins; never
        // replace it a fraction of a second after the player starts.
        if (localSelectedSub() < 0 && localSelectSub(list[target].index)) {
          localUnhideSubtitleCue();
          localPlayback.subtitleLabel = list[target].label || '';
          return;
        }
        if (localSelectedSub() >= 0) {
          localUnhideSubtitleCue();
          return;
        }
      }
      if (tries === 6) {
        // The player may have started before data.subtitles was applied.
        try { Lampa.Player.subtitles(list); } catch (e) {}
      }
      if (tries < 30) setTimeout(attempt, 250);
    }
    setTimeout(attempt, 100);
  }

  // Embedded tracks are extracted on the server by scanning the whole file.
  // A 4K remux takes minutes, far beyond one HTTP request, so the track is
  // selected immediately and a small poll activates it when the file is
  // ready.  Sidecars are served directly and never need this.
  var localSubtitleWatch = {};
  var localSubtitleMonitor = null;

  function localSubtitleByIndex(index) {
    var list = localPlayback.subtitles || [];
    for (var i = 0; i < list.length; i++) {
      if (Number(list[i] && list[i].index) === Number(index)) return list[i];
    }
    return null;
  }

  function localSubtitleApiPath(url) {
    url = String(url || '');
    if (url.indexOf(API_BASE) === 0) return url.slice(API_BASE.length);
    return url;
  }

  function localApplySubtitleSelection(index) {
    try { Lampa.Player.subtitles(localPlayback.subtitles); } catch (e) { return false; }
    if (!localSelectSub(index)) return false;
    localUnhideSubtitleCue();
    var item = localSubtitleByIndex(index);
    if (item) localPlayback.subtitleLabel = item.label || '';
    return true;
  }

  function localWatchEmbeddedSubtitle(index, session) {
    index = Number(index);
    if (!(index >= 2000)) return;
    var item = localSubtitleByIndex(index);
    var watch = { session: session };
    if (!item || !item.embedded) return;
    if (localSubtitleWatch[index] && localSubtitleWatch[index].session === session) return;
    localSubtitleWatch[index] = watch;
    var attempts = 0;
    var announced = false;
    function stop() {
      // A previous episode may still have a watcher for the same embedded
      // index; only the owner removes its entry.
      if (localSubtitleWatch[index] === watch) delete localSubtitleWatch[index];
    }
    function check() {
      if (session !== localPlayback.subtitleSession) { stop(); return; }
      if (localSelectedSub() !== index) { stop(); return; }
      var current = localSubtitleByIndex(index);
      var token = localPlayback.token || getToken();
      if (!current || !token) { stop(); return; }
      getApi(
        localSubtitleApiPath(current.url) +
          (String(current.url).indexOf('?') >= 0 ? '&' : '?') + 'warm=1',
        token,
        function (err, data) {
          if (session !== localPlayback.subtitleSession) { stop(); return; }
          if (localSelectedSub() !== index) { stop(); return; }
          if (!err && data && data.ready) {
            if (localApplySubtitleSelection(index) && announced) {
              toast('Субтитры включены', 2200);
            }
            stop();
            return;
          }
          if (!err && data && data.failed) {
            toast('Не удалось извлечь встроенные субтитры', 4000);
            stop();
            return;
          }
          attempts++;
          // Explain the wait only after a short check: a cached track is
          // ready immediately and must not flash a "preparing" toast.
          if (!announced && attempts >= 2) {
            announced = true;
            toast('Субтитры готовятся…', 3500);
          }
          if (attempts >= 240 || (err && err.status === 401)) { stop(); return; }
          setTimeout(check, 4000);
        },
        15000
      );
    }
    setTimeout(check, 2500);
  }

  function localStartSubtitleMonitor(session) {
    if (localSubtitleMonitor) clearInterval(localSubtitleMonitor);
    // The old player has been destroyed by now.  Remember this episode's key
    // before the next playlist transition changes subtitleKey.
    localPlayback.activeSubtitleKey = localPlayback.subtitleKey;
    localPlayback.localActive = true;
    var last = -2;
    var idle = 0;
    localSubtitleMonitor = setInterval(function () {
      if (session !== localPlayback.subtitleSession) {
        clearInterval(localSubtitleMonitor);
        localSubtitleMonitor = null;
        return;
      }
      var video = null;
      try { video = Lampa.PlayerVideo.video(); } catch (e) {}
      if (!video) {
        // Playlist transitions briefly destroy the element; only give up
        // after the player has been closed for a while.
        idle++;
        if (idle > 30) {
          clearInterval(localSubtitleMonitor);
          localSubtitleMonitor = null;
        }
        return;
      }
      idle = 0;
      var selected = localSelectedSub();
      if (selected === last) return;
      last = selected;
      if (selected >= 2000) localWatchEmbeddedSubtitle(selected, session);
    }, 1000);
  }

  function localRememberSubtitleChoice() {
    try {
      if (!localPlayback.localActive) return;
      var video = Lampa.PlayerVideo.video();
      var subs = video && video.customSubs;
      var key = localPlayback.activeSubtitleKey || localPlayback.subtitleKey;
      if (!subs || !key) return;
      for (var i = 0; i < subs.length; i++) {
        if (subs[i] && subs[i].selected) {
          localSubtitleMemoryLoad();
          localSubtitleMemory[key] = {
            label: subs[i].label || '',
            lang: localSubtitleLanguage(subs[i])
          };
          localSubtitleMemorySave();
          return;
        }
      }
    } catch (e) {}
  }

  function localStreamUrl(kind, rel, token) {
    return API_BASE + '/stream?type=' + encodeURIComponent(kind) +
      '&name=' + encodeURIComponent(rel) + '&token=' + encodeURIComponent(token);
  }

  function localHlsUrl(key, token) {
    return API_BASE + '/hls/index.m3u8?key=' + encodeURIComponent(key) +
      '&token=' + encodeURIComponent(token);
  }

  function localSubtitleUrl(kind, rel, token, index) {
    return API_BASE + '/subtitle?type=' + encodeURIComponent(kind) +
      '&name=' + encodeURIComponent(rel) + '&index=' + encodeURIComponent(index) +
      '&token=' + encodeURIComponent(token);
  }

  function localLanguageLabel(code) {
    var normalized = normalizeLanguageCode(code);
    if (normalized) return languageDef(normalized).title;
    return String(code || '').toUpperCase();
  }

  function localAudioTitle(track, index) {
    var lang = localLanguageLabel(track.language);
    var title = String(track.title || track.handler_name || track.name || '').trim();
    var codec = String(track.codec || '').toUpperCase();
    var channels = Number(track.channels) || 0;
    var parts = [];
    if (title) parts.push(title);
    if (lang) parts.push(lang);
    if (codec) parts.push(codec + (channels > 2 ? ' ' + channels + 'ch' : ''));
    return parts.join(' · ') || ('Дорожка ' + (index + 1));
  }

  // Lampa's own track menu renders "number / language / label" and only
  // falls back to name when language is empty.  Our items therefore carry the
  // human-readable voice-over title in language (a track tag, not a code), so
  // a file with "Wakanim"/"Anilibria" tracks no longer shows "01 / rus".
  function pickLocalAudio(audio, card) {
    var list = audio || [];
    card = card || localPlayback.card || null;
    var prefs = autoplayPrefsFor(card);
    var pref = String(prefs.audio || 'ru');
    if (pref === 'any') {
      for (var a = 0; a < list.length; a++) {
        if (String(list[a].language || '').toLowerCase().match(/^(rus|ru)$/)) return list[a].index;
      }
      return list.length ? list[0].index : null;
    }
    var want = pref === 'original' ? originalLanguageOf(card) : pref;
    var i;
    if (want) {
      for (i = 0; i < list.length; i++) {
        if (languageCodeFromText(list[i].language) === want) return list[i].index;
      }
    }
    if (pref === 'original') {
      // Unknown original language: the first non-Russian track is the best
      // guess, otherwise the first track.
      for (i = 0; i < list.length; i++) {
        var code = languageCodeFromText(list[i].language);
        if (code && code !== 'ru') return list[i].index;
      }
      return list.length ? list[0].index : null;
    }
    for (i = 0; i < list.length; i++) {
      var lang = String(list[i].language || '').toLowerCase();
      if (lang === 'rus' || lang === 'ru') return list[i].index;
    }
    return list.length ? list[0].index : null;
  }

  // Lampa keys torrent progress by the card's original title.  A local card
  // usually has a translated title only, so use the cached TMDB original title
  // when it is available; that keeps local and torrent progress on one hash.
  function localTimelineName(card, rel) {
    var local = card && card._local;
    var name = '';
    if (card && (card.source === 'tmdb' || card.source === 'cub')) {
      name = card.original_name || card.original_title || '';
    }
    if (!name && local) {
      name = local.original_title || local.original_name || '';
      if (!name) {
        try {
          libraryPosterStoreLoad();
          var cached = libraryPosterCache[libraryPosterKey(local.kind, local)];
          if (cached && cached.original_title) name = cached.original_title;
        } catch (e) {}
      }
    }
    return name ||
      (card && (card.original_name || card.original_title || card.name || card.title)) ||
      rel || '';
  }

  // A local card has an id like "local-series-...", which produces a different
  // Timeline.link key than the TMDB card.  When the library knows the TMDB id,
  // build a tiny pseudo card for the link so resume works across both sources.
  function localTimelineCard(card, original) {
    var tmdb = localTmdbId(card);
    if (!tmdb) return card;
    if (card && (card.source === 'tmdb' || card.source === 'cub')) return card;
    return {
      id: tmdb,
      source: 'tmdb',
      original_name: original,
      original_title: original,
      name: original
    };
  }

  function localTimeline(card, season, episode, rel) {
    if (!Lampa || !Lampa.Timeline || !Lampa.Timeline.view) return null;
    var original = localTimelineName(card, rel);
    var linkCard = localTimelineCard(card, original);
    var hash;
    var link;
    if (season && episode) {
      season = Number(season) || 1;
      episode = Number(episode) || 1;
      hash = Lampa.Utils.hash([season, season > 10 ? ':' : '', episode, original].join(''));
      link = Lampa.Timeline.link(linkCard, season, episode);
    } else {
      // Lampa keys a movie's resume by its original title, so local playback
      // continues exactly where torrent playback stopped.
      hash = Lampa.Utils.hash(String(original));
      link = Lampa.Timeline.link(linkCard);
    }
    try {
      return Lampa.Timeline.view(hash, link);
    } catch (e) {
      return null;
    }
  }

  function loadLocalSeasons(kind, rel, callback) {
    var token = getToken();
    if (!token) {
      callback({ seasons: {} });
      return;
    }
    var key = kind + '|' + rel;
    var cached = localSeasonsCache[key];
    if (cached && Date.now() - cached.at < 30000) {
      callback(cached.data);
      return;
    }
    getApi(
      '/library/seasons?type=' + encodeURIComponent(kind) +
        '&path=' + encodeURIComponent(rel),
      token,
      function (err, data) {
        if (err) {
          callback({ seasons: {} });
          return;
        }
        localSeasonsCache[key] = { at: Date.now(), data: data };
        callback(data);
      },
      25000
    );
  }

  function localTmdbId(card) {
    var local = card && card._local;
    var value = local && local.tmdbid;
    if (!value && card && card.source === 'tmdb') value = card.id;
    return String(value || '').replace(/\D/g, '');
  }

  function prepareLocalEpisode(episode, card) {
    var params = {};
    var onEnter = null;
    try {
      Object.defineProperty(params, 'onEnter', {
        configurable: true,
        enumerable: true,
        get: function () { return onEnter; },
        set: function (value) {
          if (typeof value !== 'function') {
            onEnter = value;
            return;
          }
          var original = value;
          onEnter = function (item) {
            var data = (item && item.data) || episode;
            var active = null;
            try { active = Lampa.Activity.active(); } catch (e) {}
            state.localEpisode = {
              season: Number(data.season_number || episode.season_number) || 1,
              episode: Number(data.episode_number || episode.episode_number) || 1,
              name: data.name || episode.name || ''
            };
            state.localEpisodeCard = card;
            // A local episode row plays its own file straight away; the
            // torrent/Shots source picker must not appear for these rows.
            if (active && active.local_episodes) {
              playLocalEpisode(
                card,
                state.localEpisode.season,
                state.localEpisode.episode
              );
              return;
            }
            return original.apply(this, arguments);
          };
        }
      });
      Object.defineProperty(episode, 'params', {
        configurable: true,
        enumerable: true,
        get: function () { return params; },
        set: function (value) {
          if (!value || typeof value !== 'object') return;
          for (var key in value) {
            if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
            if (key === 'onEnter') params.onEnter = value[key];
            else params[key] = value[key];
          }
        }
      });
    } catch (e) {}
    return episode;
  }

  function buildLocalSeason(localSeason, tmdbSeason, card, maxSeason) {
    var tmdbByNumber = {};
    ((tmdbSeason && tmdbSeason.episodes) || []).forEach(function (item) {
      tmdbByNumber[Number(item.episode_number)] = item;
    });
    var episodes = [];
    (localSeason.episodes || []).forEach(function (localEpisode, index) {
      var number = Number(localEpisode.episode_number) || (index + 1);
      var tmdb = tmdbByNumber[number] || {};
      var episode = {
        id: tmdb.id || ('local-' + (localSeason.season_number || 1) + '-' + number),
        season_number: Number(localEpisode.season_number) || Number(localSeason.season_number) || 1,
        episode_number: number,
        name: tmdb.name || localEpisode.name || ('Серия ' + number),
        overview: tmdb.overview || localEpisode.overview || '',
        still_path: tmdb.still_path || localEpisode.still_path || '',
        air_date: tmdb.air_date || localEpisode.air_date || '',
        runtime: Number(tmdb.runtime || localEpisode.runtime) || 0,
        episode_type: tmdb.episode_type || '',
        _local: localEpisode._local || {}
      };
      episodes.push(prepareLocalEpisode(episode, card));
    });
    episodes.sort(function (a, b) {
      return Number(a.episode_number) - Number(b.episode_number);
    });
    var seasonNumber = Number(localSeason.season_number) || 1;
    return {
      season_number: seasonNumber,
      name: (tmdbSeason && tmdbSeason.name) || localSeason.name || ('Сезон ' + seasonNumber),
      overview: (tmdbSeason && tmdbSeason.overview) || localSeason.overview || '',
      air_date: (tmdbSeason && tmdbSeason.air_date) || localSeason.air_date || '',
      poster_path: (tmdbSeason && tmdbSeason.poster_path) || localSeason.poster_path || '',
      episode_count: episodes.length,
      episodes: episodes,
      episodes_original: episodes,
      seasons_count: Number(maxSeason) || seasonNumber
    };
  }

  function localSeasonsMerged(card, from, callback) {
    var local = card && card._local;
    if (!local || local.kind !== 'series') {
      callback({});
      return;
    }
    loadLocalSeasons(local.kind, local.rel, function (raw) {
      var rawSeasons = (raw && raw.seasons) || {};
      var maxSeason = Number(raw && raw.number_of_seasons) || 0;
      var wanted = (from && from.length ? from : Object.keys(rawSeasons))
        .map(function (value) { return Number(value); })
        .filter(function (value) { return value > 0; });
      var result = {};
      var pending = wanted.length;
      if (!pending) {
        callback(result);
        return;
      }
      function done() {
        pending--;
        if (pending <= 0) callback(result);
      }
      var tmdbId = localTmdbId(card);
      wanted.forEach(function (seasonNumber) {
        var localSeason = rawSeasons[String(seasonNumber)];
        if (!localSeason) {
          result[seasonNumber] = null;
          done();
          return;
        }
        if (!tmdbId || !Lampa.Api.sources.tmdb || !Lampa.Api.sources.tmdb.get) {
          result[seasonNumber] = buildLocalSeason(localSeason, null, card, maxSeason);
          done();
          return;
        }
        Lampa.Api.sources.tmdb.get(
          'tv/' + tmdbId + '/season/' + seasonNumber,
          {},
          function (json) {
            result[seasonNumber] = buildLocalSeason(localSeason, json, card, maxSeason);
            done();
          },
          function () {
            result[seasonNumber] = buildLocalSeason(localSeason, null, card, maxSeason);
            done();
          }
        );
      });
    });
  }

  function chooseLocalSeason(localData, onlineEpisodes) {
    var seasons = (localData && localData.seasons) || {};
    var numbers = Object.keys(seasons)
      .map(function (value) { return Number(value); })
      .filter(function (value) { return value > 0; });
    if (!numbers.length) return 0;
    var onlineNumber = onlineEpisodes && Number(onlineEpisodes.season_number);
    if (onlineNumber && seasons[String(onlineNumber)]) return onlineNumber;
    var best = 0;
    var bestTime = -1;
    numbers.forEach(function (number) {
      var season = seasons[String(number)] || {};
      (season.episodes || []).forEach(function (episode) {
        var mtime = Number(episode._local && episode._local.mtime) || 0;
        if (mtime > bestTime) {
          bestTime = mtime;
          best = number;
        }
      });
    });
    return best || numbers[numbers.length - 1];
  }

  function applyLocalFull(data, movie, localData) {
    if (!data || !movie || !localData || !localData.seasons) return;
    var seasons = localData.seasons;
    var numbers = Object.keys(seasons)
      .map(function (value) { return Number(value); })
      .filter(function (value) { return value > 0; })
      .sort(function (a, b) { return a - b; });
    if (!numbers.length) return;

    var byNumber = {};
    (Array.isArray(movie.seasons) ? movie.seasons : []).forEach(function (season) {
      if (season && Number(season.season_number) > 0) byNumber[Number(season.season_number)] = season;
    });
    var totalEpisodes = 0;
    numbers.forEach(function (number) {
      var season = seasons[String(number)] || {};
      var count = (season.episodes || []).length;
      totalEpisodes += count;
      if (byNumber[number]) {
        if (!byNumber[number].episode_count) byNumber[number].episode_count = count;
        if (!byNumber[number].name) byNumber[number].name = season.name;
      } else {
        byNumber[number] = {
          season_number: number,
          name: season.name || ('Сезон ' + number),
          episode_count: count,
          air_date: season.air_date || '',
          poster_path: season.poster_path || '',
          overview: season.overview || ''
        };
      }
    });
    movie.seasons = Object.keys(byNumber)
      .map(function (key) { return byNumber[key]; })
      .sort(function (a, b) { return Number(a.season_number) - Number(b.season_number); });
    movie.number_of_seasons = Math.max(Number(movie.number_of_seasons) || 0, numbers[numbers.length - 1]);
    movie.number_of_episodes = Math.max(Number(movie.number_of_episodes) || 0, totalEpisodes);

    var displayNumber = chooseLocalSeason(localData, data.episodes);
    if (!displayNumber) return;
    var tmdbSeason = data.episodes && Number(data.episodes.season_number) === displayNumber
      ? data.episodes : null;
    var built = buildLocalSeason(seasons[String(displayNumber)], tmdbSeason, movie, numbers[numbers.length - 1]);
    // component$n splits episodes_original by date gaps when seasons_count > 1;
    // that would renumber our real seasons.  The full row is one season, the
    // native episodes screen fetches the other seasons through Api.seasons().
    data.episodes = {
      season_number: built.season_number,
      name: built.name,
      overview: built.overview,
      air_date: built.air_date,
      poster_path: built.poster_path,
      episodes: built.episodes
    };
  }

  function patchTmdbLocalSeasons() {
    if (!window.Lampa || !Lampa.Api || !Lampa.Api.sources || !Lampa.Api.sources.tmdb) return;
    var tmdb = Lampa.Api.sources.tmdb;
    if (!tmdb.seasons || tmdb.__mediaLocalSeasons) return;
    var original = tmdb.seasons;
    tmdb.seasons = function (tv, from, oncomplete) {
      if (!tv || !tv._local || tv._local.kind !== 'series') {
        return original.apply(this, arguments);
      }
      var seasons = (from && from.length ? from : [1])
        .map(function (value) { return Number(value); })
        .filter(function (value) { return value > 0; });
      var local = tv._local;
      var localData = null;
      var tmdbData = null;
      var localDone = false;
      var tmdbDone = false;
      var finished = false;
      var timer = setTimeout(function () {
        tmdbDone = true;
        finish();
      }, 8000);
      function finish() {
        if (finished || !localDone || !tmdbDone) return;
        finished = true;
        clearTimeout(timer);
        var result = {};
        seasons.forEach(function (number) {
          var localSeason = localData && localData.seasons && localData.seasons[String(number)];
          var tmdbSeason = tmdbData && tmdbData[number];
          if (!localSeason) {
            if (tmdbSeason) result[number] = tmdbSeason;
            return;
          }
          result[number] = buildLocalSeason(
            localSeason,
            tmdbSeason,
            tv,
            localData.number_of_seasons
          );
        });
        oncomplete(result);
      }
      loadLocalSeasons(local.kind, local.rel, function (data) {
        localData = data || { seasons: {} };
        localDone = true;
        finish();
      });
      try {
        original.call(this, tv, seasons, function (data) {
          tmdbData = data || {};
          tmdbDone = true;
          finish();
        });
      } catch (e) {
        tmdbDone = true;
        finish();
      }
    };
    tmdb.__mediaLocalSeasons = true;
  }

  function buildLocalSubtitles(kind, rel, token, sidecars, embedded) {
    var out = [];
    var seen = {};
    function add(item) {
      var key = String(item.url || '');
      if (!key || seen[key]) return;
      seen[key] = true;
      out.push(item);
    }
    (sidecars || []).forEach(function (sub, index) {
      if (!sub || !sub.rel) return;
      var ext = String(sub.rel).split('.').pop().toLowerCase();
      add({
        index: 1000 + index,
        label: sub.label || sub.name || ('Субтитры ' + (index + 1)),
        url: API_BASE + '/stream?type=' + encodeURIComponent(kind) +
          '&name=' + encodeURIComponent(sub.rel) + '&token=' + encodeURIComponent(token),
        ass: ext === 'ass' || ext === 'ssa'
      });
    });
    (embedded || []).forEach(function (sub, index) {
      var codec = String(sub.codec || '').toLowerCase();
      if (/(?:pgs|pgssub|dvd|dvb|xsub|vobsub)/.test(codec)) return;
      var lang = String(sub.language || '').toUpperCase();
      var title = String(sub.title || '').trim() ||
        (sub.forced ? 'Forced' : '');
      add({
        index: 2000 + index,
        label: [lang, title].filter(Boolean).join(' · ') || ('Встроенные ' + (index + 1)),
        url: localSubtitleUrl(kind, rel, token, sub.index),
        ass: codec === 'ass' || codec === 'ssa',
        embedded: true,
        forced: Boolean(sub.forced)
      });
    });
    return out;
  }

  function warmLocalSubtitles(kind, rel, token, embedded) {
    // Extracting an embedded track from a large MKV scans the whole file.
    // Start it only after the first fragments have played, so it never
    // competes with the transcode during startup.  Warm the track the
    // auto-picker would choose, not the first one in the file: a remux often
    // starts with a small "Forced" signs track.
    if (!embedded || !embedded.length) return;
    var list = localPlayback.subtitles || [];
    var target = localPickSubtitle(list);
    var item = target >= 0 ? list[target] : null;
    if (!item || !item.embedded) {
      item = null;
      for (var i = 0; i < list.length; i++) {
        if (list[i] && list[i].embedded && !list[i].forced) {
          item = list[i];
          break;
        }
      }
    }
    if (!item || !item.embedded) return;
    setTimeout(function () {
      try {
        fetch(item.url + (String(item.url).indexOf('?') >= 0 ? '&' : '?') + 'warm=1', {
          headers: { Authorization: 'Bearer ' + token }
        }).catch(function () {});
      } catch (e) {}
    }, 12000);
  }

  function buildLocalVoiceovers(audio, currentIndex) {
    if (!audio || audio.length <= 1) return null;
    return audio.map(function (track, index) {
      var trackIndex = Number(track.index);
      var title = localAudioTitle(track, index);
      var item = {
        title: title,
        name: title,
        // Lampa's track menu prefers language over name, so put the readable
        // voice-over name here instead of the bare ISO code.
        language: title,
        selected: trackIndex === Number(currentIndex),
        ignore_translate: true
      };
      Object.defineProperty(item, 'enabled', {
        configurable: true,
        enumerable: false,
        get: function () {
          return localPlayback.audioIndex === trackIndex;
        },
        set: function (value) {
          if (value) switchLocalAudio(trackIndex);
        }
      });
      return item;
    });
  }

  function localCurrentTime() {
    try {
      var video = Lampa.PlayerVideo.video();
      return video ? (video.currentTime || 0) : 0;
    } catch (e) {
      return 0;
    }
  }

  function localSelectedSub() {
    try {
      var video = Lampa.PlayerVideo.video();
      var subs = video && video.customSubs;
      for (var i = 0; subs && i < subs.length; i++) {
        if (subs[i] && subs[i].selected && Number(subs[i].index) >= 0) {
          return Number(subs[i].index);
        }
      }
    } catch (e) {}
    return -1;
  }

  function localSelectSub(index) {
    try {
      var video = Lampa.PlayerVideo.video();
      var subs = video && video.customSubs;
      for (var i = 0; subs && i < subs.length; i++) {
        if (Number(subs[i].index) === Number(index)) {
          subs[i].mode = 'showing';
          subs[i].selected = true;
          return true;
        }
      }
    } catch (e) {}
    return false;
  }

  // Re-applies the position and the selected subtitle after a quality or
  // audio switch recreates the video element.
  function localRestoreAfterReload(time, selectedSub) {
    var done = false;
    function handler() { restore(); }
    function restore() {
      if (done) return;
      done = true;
      try { Lampa.PlayerVideo.listener.remove('loadeddata', handler); } catch (e) {}
      try { if (time > 1) Lampa.PlayerVideo.to(time); } catch (e) {}
      try {
        if (localPlayback.subtitles && localPlayback.subtitles.length) {
          Lampa.Player.subtitles(localPlayback.subtitles);
          if (selectedSub >= 0) {
            localSelectSub(selectedSub);
            localUnhideSubtitleCue();
          } else {
            localAutoSelectSubtitle(localPlayback.subtitles);
          }
        }
      } catch (e) {}
    }
    try { Lampa.PlayerVideo.listener.follow('loadeddata', handler); } catch (e) {}
    setTimeout(restore, 15000);
  }

  function switchLocalAudio(index) {
    if (localPlayback.switching) return;
    if (Number(index) === Number(localPlayback.audioIndex)) return;
    localPlayback.switching = true;
    var time = localCurrentTime();
    var selectedSub = localSelectedSub();
    var kind = localPlayback.kind;
    var rel = localPlayback.rel;
    var token = localPlayback.token;
    var query = '/hls/prepare?vod=1&type=' + encodeURIComponent(kind) +
      '&name=' + encodeURIComponent(rel) + '&audio=' + encodeURIComponent(index);
    if (localPlayback.width) query += '&width=' + encodeURIComponent(localPlayback.width);
    getApi(
      query,
      token,
      function (err, prep) {
        localPlayback.switching = false;
        if (err || !prep || !prep.key) {
          toast('Не удалось переключить дорожку: ' + ((err && err.message) || 'ошибка'), 5000);
          return;
        }
        localPlayback.audioIndex = Number(index);
        localPlayback.url = localHlsUrl(prep.key, token);
        localPlayback.audio = (prep && prep.audio) || localPlayback.audio;
        var data = Lampa.Player.playdata();
        if (data) data.url = localPlayback.url;
        try { Lampa.Player.subtitles([]); } catch (e) {}
        try { Lampa.PlayerVideo.destroy(true); } catch (e) {}
        localRestoreAfterReload(time, selectedSub);
        Lampa.PlayerVideo.url(localPlayback.url, true);
      },
      30000
    );
  }

  function localHeightLabel(width, sourceWidth, sourceHeight) {
    if (!width || !sourceWidth || !sourceHeight) return '';
    var height = Math.round(width * sourceHeight / sourceWidth);
    height = Math.max(120, Math.round(height / 10) * 10);
    return height + 'p';
  }

  // Build the quality list from the real source size.  The original file is
  // always the top entry (copy for browser-friendly files, the widest encode
  // otherwise); lower entries are cheaper encodes for weak hardware.
  function localQualityPlan(source) {
    var plan = [];
    var sourceWidth = Number(source.sourceWidth) || 0;
    var sourceHeight = Number(source.sourceHeight) || 0;
    var maxWidth = Number(source.maxWidth) || (sourceWidth ? Math.min(LOCAL_MAX_WIDTH, sourceWidth) : 0);
    if (!maxWidth && sourceWidth) maxWidth = Math.min(LOCAL_MAX_WIDTH, sourceWidth);
    maxWidth -= maxWidth % 2;
    // The plan describes the file, not the quality that is playing right now:
    // switching to 360p must not hide the original 400p entry.
    var originalDirect = source.originalDirect !== undefined
      ? Boolean(source.originalDirect)
      : Boolean(source.direct);
    var labels = {};
    function push(option) {
      if (!option || !option.label || labels[option.label]) return;
      labels[option.label] = true;
      plan.push(option);
    }
    if (originalDirect) {
      var directLabel = localHeightLabel(sourceWidth, sourceWidth, sourceHeight) || 'Оригинал';
      push({ label: directLabel, direct: true, width: sourceWidth });
    }
    // A 4K/8K source used to be silently capped at the transcode width.  The
    // original resolution is always an explicit entry; direct-compatible
    // files already play the original above, this one covers HEVC/HDR files
    // that have to be re-encoded.  It is slower, so it is labelled.
    if (!originalDirect && sourceWidth) {
      var fullLabel = localHeightLabel(sourceWidth, sourceWidth, sourceHeight);
      if (fullLabel) {
        var fullSlow = Boolean(maxWidth) && sourceWidth > maxWidth;
        push({
          label: fullSlow ? fullLabel + ' · полный' : fullLabel,
          width: sourceWidth,
          direct: false,
          slow: fullSlow
        });
      }
    }
    // Offer the default encode plus a 1440p-class step and cheaper sizes.
    var widths = [2560, maxWidth, 1920, 1280, 960, 640, 480];
    var seenWidth = {};
    for (var w = 0; w < widths.length; w++) {
      var width = Number(widths[w]) || 0;
      if (!width) continue;
      if (sourceWidth) width = Math.min(width, sourceWidth);
      width -= width % 2;
      if (width < 240) continue;
      // The full source width is already an entry above; never duplicate it.
      if (sourceWidth && width >= sourceWidth) continue;
      if (seenWidth[width]) continue;
      seenWidth[width] = true;
      var label = localHeightLabel(width, sourceWidth, sourceHeight) || (width + 'p');
      push({
        label: label,
        width: width,
        direct: false,
        slow: width >= 2560 || (maxWidth && width > maxWidth)
      });
    }
    plan.sort(function (a, b) {
      if (a.direct && !b.direct) return -1;
      if (!a.direct && b.direct) return 1;
      return (Number(b.width) || 0) - (Number(a.width) || 0);
    });
    return plan.slice(0, 7);
  }

  function buildLocalQuality(source) {
    var plan = localQualityPlan(source);
    if (plan.length < 2) return null;
    var quality = {};
    plan.forEach(function (option) {
      var entry = {
        label: option.direct ? 'оригинал' : option.label,
        call: function (instance, callback) {
          switchLocalQuality(option, callback);
        }
      };
      var selected = option.direct
        ? source.direct
        : (!source.direct && Number(option.width) === Number(source.width));
      if (selected) entry.url = source.url;
      quality[option.label] = entry;
    });
    return quality;
  }

  function switchLocalQuality(option, callback) {
    if (localPlayback.switching) {
      callback(localPlayback.url);
      return;
    }
    localPlayback.switching = true;
    var time = localCurrentTime();
    var selectedSub = localSelectedSub();
    var kind = localPlayback.kind;
    var rel = localPlayback.rel;
    var token = localPlayback.token;
    resolveLocalSource(kind, rel, token, {
      width: option.direct ? null : option.width,
      direct: option.direct === true,
      forceEncode: option.direct !== true,
      audioIndex: localPlayback.audioIndex,
      card: localPlayback.card,
      sidecars: localPlayback.sidecars || []
    }, function (err, source) {
      localPlayback.switching = false;
      if (err) {
        toast('Не удалось переключить качество: ' + (err.message || 'ошибка'), 5000);
        callback(localPlayback.url);
        return;
      }
      applyLocalPlaybackSource(source);
      var data = Lampa.Player.playdata();
      if (data) {
        data.url = source.url;
        data.quality = localPlayback.quality || undefined;
        data.voiceovers = localPlayback.voiceovers || undefined;
        data.subtitles = localPlayback.subtitles;
        try {
          var list = Lampa.PlayerPlaylist.get();
          for (var i = 0; i < list.length; i++) {
            if (Number(list[i].season) === Number(data.season) &&
                Number(list[i].episode) === Number(data.episode)) {
              list[i].url = source.url;
              list[i].quality = localPlayback.quality || undefined;
              break;
            }
          }
        } catch (e) {}
      }
      localRestoreAfterReload(time, selectedSub);
      callback(source.url);
    });
  }

  function applyLocalPlaybackSource(source) {
    localPlayback.kind = source.kind;
    localPlayback.rel = source.rel;
    localPlayback.token = source.token;
    localPlayback.url = source.url;
    localPlayback.audio = source.audio || [];
    localPlayback.audioIndex = source.audioIndex;
    localPlayback.subtitles = source.subtitles || [];
    localPlayback.sidecars = source.sidecars || [];
    localPlayback.direct = Boolean(source.direct);
    localPlayback.originalDirect = source.originalDirect !== undefined
      ? Boolean(source.originalDirect)
      : Boolean(source.direct);
    localPlayback.width = source.direct ? null : (Number(source.width) || null);
    localPlayback.sourceWidth = Number(source.sourceWidth) || 0;
    localPlayback.sourceHeight = Number(source.sourceHeight) || 0;
    localPlayback.maxWidth = Number(source.maxWidth) || 0;
    localPlayback.quality = buildLocalQuality(source);
    localPlayback.voiceovers = buildLocalVoiceovers(source.audio, source.audioIndex);
    source.quality = localPlayback.quality;
    source.voiceovers = localPlayback.voiceovers;
    return localPlayback.quality;
  }

  function applyLocalPlaylistSource(item, source, activate) {
    if (!item) return;
    // Keep the audio/subtitle context in sync with the episode that is about
    // to play.  Without this the audio switch and the subtitle restore used
    // the previous episode's file after a playlist transition.
    localPlayback.card = item.card || localPlayback.card;
    var quality = applyLocalPlaybackSource(source);
    item.url = source.url;
    item.audio = source.audio;
    item.audioIndex = source.audioIndex;
    item.subtitles = localPlayback.subtitles;
    item.voiceovers = localPlayback.voiceovers;
    item.quality = quality;
    item.direct = source.direct;
    item._localSource = source;
    // Playlist rows are played directly by Lampa (next/previous episode), not
    // through startLocalLampa, so they need the same generous HLS timeouts.
    item.hls_manifest_timeout = 65000;
    item.hls_retry_timeout = 120000;
    if (activate) {
      localPlayback.subtitleKey = localSubtitleMemoryKey(source.kind, {
        card: item.card,
        title: item.title || item.fname || '',
        fname: item.fname || item.title || ''
      }, source);
      localPlayback.subtitleSession++;
      var session = localPlayback.subtitleSession;
      var tries = 0;
      function begin() {
        tries++;
        if (session !== localPlayback.subtitleSession) return;
        var data = null;
        try { data = Lampa.Player.playdata(); } catch (e) {}
        if (data === item) {
          localStartSubtitleMonitor(session);
          localAutoSelectSubtitle(localPlayback.subtitles);
          warmLocalSubtitles(source.kind, source.rel, source.token, source.embedded || []);
          return;
        }
        if (tries < 40) setTimeout(begin, 250);
      }
      setTimeout(begin, 200);
    }
  }

  function buildLocalPlaylist(card, season, episodes) {
    var items = [];
    (episodes || []).forEach(function (episode) {
      var local = episode && episode._local;
      if (!local || !local.play_rel) return;
      var number = Number(episode.episode_number) || 1;
      var name = episode.name || ('Серия ' + number);
      var img = episode.still_path ? Lampa.Api.img(episode.still_path) : localCardImage(card);
      var item = {
        title: number + ' / ' + name,
        fname: name,
        subtitle: 'Серия: ' + number,
        card: card,
        season: Number(season),
        episode: number,
        air_date: episode.air_date || '',
        img: img,
        thumbnail: img,
        timeline: localTimeline(card, season, number, local.play_rel),
        _localKind: 'series',
        _localRel: local.play_rel,
        _localSeriesRel: (card && card._local && card._local.rel) || local.play_rel,
        _localSidecars: local.subtitles || []
      };
      item.url = function (done) {
        prepareLocalPlaylistItem(item, done);
      };
      items.push(item);
    });
    return items;
  }

  function prepareLocalPlaylistItem(item, done) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { prepareLocalPlaylistItem(item, done); });
      return;
    }
    resolveLocalSource(item._localKind || 'series', item._localRel, token, {
      card: item.card,
      sidecars: item._localSidecars || []
    }, function (err, source) {
      if (err || !source) {
        toast('Не удалось подготовить серию: ' + ((err && err.message) || 'ошибка'), 6000);
        // Do not leave Lampa waiting on a lazy URL forever.
        if (localPlayback.url) item.url = localPlayback.url;
        done();
        return;
      }
      applyLocalPlaylistSource(item, source, true);
      done();
    });
  }

  function startLocalLampa(source, meta) {
    meta = meta || {};
    localPlayback.card = meta.card || null;
    var quality = applyLocalPlaybackSource(source);
    localPlayback.subtitleKey = localSubtitleMemoryKey(source.kind, meta, source);
    var data = {
      url: source.url,
      title: meta.title || meta.fname || '',
      fname: meta.fname || meta.title || '',
      subtitle: meta.subtitle || '',
      air_date: meta.air_date || '',
      card: meta.card || undefined,
      img: meta.img || undefined,
      season: meta.season || undefined,
      episode: meta.episode || undefined,
      timeline: meta.timeline || undefined,
      _localKind: source.kind,
      _localRel: source.rel,
      _localSeriesRel: meta.seriesRel ||
        (meta.card && meta.card._local && meta.card._local.rel) ||
        source.rel,
      subtitles: localPlayback.subtitles,
      launch_player: 'inner',
      hls_manifest_timeout: 65000,
      hls_retry_timeout: 120000
    };
    if (localPlayback.voiceovers) data.voiceovers = localPlayback.voiceovers;
    if (quality) data.quality = quality;
    if (meta.playlist && meta.playlist.length > 1) {
      data.playlist = meta.playlist;
      applyLocalPlaylistSource(meta.playlistItem, source);
    }
    // Keep the preparation overlay visible until the player reports that it
    // has started.  installEntryStatusHooks() hides it on 'start'/'error'.
    localPlayback.subtitleSession++;
    var subtitleSession = localPlayback.subtitleSession;
    stopLampaPlayer();
    try {
      Lampa.Player.play(data);
    } catch (e) {
      hideEntryStatus();
      toast('Не удалось открыть плеер: ' + ((e && e.message) || 'ошибка'), 6000);
      return;
    }
    // data.subtitles makes the tracks available, but Lampa's custom()
    // deliberately does not auto-select them.  Pick the Russian track (or the
    // one remembered for this title) ourselves so subtitles appear on TV,
    // mobile and desktop alike.
    localStartSubtitleMonitor(subtitleSession);
    localAutoSelectSubtitle(localPlayback.subtitles);
    warmLocalSubtitles(source.kind, source.rel, source.token, source.embedded || []);
  }

  function prepareLocalHls(kind, rel, token, audioIndex, width, callback) {
    var query = '/hls/prepare?vod=1&type=' + encodeURIComponent(kind) +
      '&name=' + encodeURIComponent(rel);
    if (audioIndex !== null && audioIndex !== undefined) {
      query += '&audio=' + encodeURIComponent(audioIndex);
    }
    if (width) query += '&width=' + encodeURIComponent(width);
    getApi(query, token, function (err, prep) {
      if (err || !prep || !prep.key) {
        callback(err || new Error('prepare failed'));
        return;
      }
      callback(null, prep);
    }, 75000);
  }

  // Probe the file and decide whether it can be streamed as-is or needs the
  // on-demand HLS encode.  `width` asks for a specific encode size (quality
  // switch); `direct` forces the original file.
  function resolveLocalSource(kind, rel, token, options, callback) {
    options = options || {};
    getApi(
      '/probe?type=' + encodeURIComponent(kind) +
        '&name=' + encodeURIComponent(rel),
      token,
      function (err, probe) {
        if (err || !probe || !probe.ok) {
          callback(err || new Error('probe failed'));
          return;
        }
        var video = probe.video || {};
        var sourceWidth = Number(video.width) || 0;
        var sourceHeight = Number(video.height) || 0;
        var audio = probe.audio || [];
        var embedded = probe.subtitles || [];
        var sidecars = options.sidecars || [];
        var directPossible = Boolean(probe.compatible);
        var wantDirect = Boolean(options.direct) ||
          (!options.width && !options.forceEncode && directPossible);
        if (options.forceEncode) wantDirect = false;
        if (wantDirect && !directPossible) wantDirect = false;
        var maxWidth = Math.min(
          Number(probe.transcode_width) || LOCAL_MAX_WIDTH,
          sourceWidth || LOCAL_MAX_WIDTH
        );
        maxWidth -= maxWidth % 2;
        if (wantDirect) {
          var directIndex = (options.audioIndex !== null && options.audioIndex !== undefined)
            ? options.audioIndex
            : pickLocalAudio(audio, options.card);
          callback(null, {
            kind: kind,
            rel: rel,
            token: token,
            direct: true,
            originalDirect: true,
            url: localStreamUrl(kind, rel, token),
            audio: audio,
            audioIndex: directIndex,
            embedded: embedded,
            sidecars: sidecars,
            subtitles: buildLocalSubtitles(kind, rel, token, sidecars, embedded),
            width: null,
            encodeWidth: sourceWidth,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maxWidth: maxWidth
          });
          return;
        }
        var audioIndex = (options.audioIndex !== null && options.audioIndex !== undefined)
          ? options.audioIndex
          : pickLocalAudio(audio, options.card);
        var encodeWidth = Number(options.width) || maxWidth;
        if (sourceWidth) encodeWidth = Math.min(encodeWidth, sourceWidth);
        encodeWidth -= encodeWidth % 2;
        prepareLocalHls(kind, rel, token, audioIndex, encodeWidth, function (err2, prep) {
          if (err2 || !prep || !prep.key) {
            callback(err2 || new Error('prepare failed'));
            return;
          }
          var actualWidth = Number(prep.width) || encodeWidth;
          callback(null, {
            kind: kind,
            rel: rel,
            token: token,
            direct: false,
            originalDirect: directPossible,
            url: localHlsUrl(prep.key, token),
            audio: (prep && prep.audio) || audio,
            audioIndex: prep && prep.audio_index !== undefined ? prep.audio_index : audioIndex,
            embedded: (prep && prep.subtitles) || embedded,
            sidecars: sidecars,
            subtitles: buildLocalSubtitles(
              kind, rel, token, sidecars, (prep && prep.subtitles) || embedded
            ),
            width: actualWidth,
            encodeWidth: actualWidth,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maxWidth: maxWidth
          });
        });
      },
      75000
    );
  }

  function localPrepareAndPlay(kind, rel, meta, token) {
    meta = meta || {};
    // Pull the server copy of the resume point once.  Lampa's timeline is
    // usually enough, but after a cache clear or on a second device it can be
    // empty while the server still remembers where the user stopped.
    if (!meta.resumeChecked && !meta.startTime) {
      meta.resumeChecked = true;
      localProgressGet(kind, rel, function (progress) {
        if (progress && progress.resume && Number(progress.time) > 5) {
          var time = Number(progress.time) || 0;
          meta.startTime = time;
          if (!meta.timeline) {
            meta.timeline = {
              time: time,
              percent: Number(progress.percent) || 0,
              duration: Number(progress.duration) || 0,
              handler: function () {}
            };
          } else {
            var known = Number(meta.timeline.time) || 0;
            if (time > known + 3) {
              meta.timeline.time = time;
              meta.timeline.percent = Number(progress.percent) || 0;
              if (progress.duration) {
                meta.timeline.duration = Number(progress.duration) || 0;
              }
            }
          }
        }
        localPrepareAndPlay(kind, rel, meta, token);
      });
      return;
    }
    // The player writes its own history entry.  Use the canonical card when
    // the title is known, so local playback and the online card share one
    // history row instead of adding a second "local-" card.
    var canonical = localCanonicalCard(meta.card);
    if (canonical && canonical !== meta.card) {
      meta.card = canonical;
      if (meta.timeline !== undefined) {
        var resumeTime = Number(meta.startTime) || Number(meta.timeline && meta.timeline.time) || 0;
        var resumePercent = Number(meta.timeline && meta.timeline.percent) || 0;
        var resumeDuration = Number(meta.timeline && meta.timeline.duration) || 0;
        meta.timeline = localTimeline(canonical, meta.season, meta.episode, rel);
        if (resumeTime > 0) {
          if (!meta.timeline) {
            meta.timeline = { time: 0, percent: 0, duration: 0, handler: function () {} };
          }
          if (!meta.timeline.time || resumeTime > Number(meta.timeline.time) + 3) {
            meta.timeline.time = resumeTime;
            meta.timeline.percent = resumePercent;
            if (resumeDuration) meta.timeline.duration = resumeDuration;
          }
        }
      }
    }
    // Local playback is never a torrent.  Drop any torrent left over from a
    // previously opened online card so the player cannot offer a stale
    // "download this release" action for a local file.
    clearTorrentState();
    showEntryStatus('Готовлю видео…', { untilPlayer: true });
    resolveLocalSource(kind, rel, token, {
      sidecars: meta.sidecars || [],
      card: meta.card || null,
      audioIndex: meta.audioIndex !== undefined ? meta.audioIndex : null,
      width: meta.width || null,
      direct: meta.direct === true
    }, function (err, source) {
      if (err || !source) {
        hideEntryStatus();
        var reason = (err && err.message) || 'ошибка';
        if (err && err.status === 0) {
          if (reason === 'timeout') reason = 'сервер не ответил, попробуйте ещё раз';
          else if (reason === 'network') reason = 'нет связи с сервером';
          else reason = 'сервер недоступен';
        }
        toast('Не удалось подготовить видео: ' + reason, 6000);
        return;
      }
      // The overlay stays up while startLocalLampa() opens the player.
      startLocalLampa(source, meta);
    });
  }


  function localCardImage(card) {
    if (!card) return '';
    try {
      if (card.backdrop_path) return Lampa.Api.img(card.backdrop_path, 'w780');
      if (card.poster_path) return Lampa.Api.img(card.poster_path, 'w500');
    } catch (e) {}
    return card.img || '';
  }

  function playLocalEpisode(card, season, episode) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { playLocalEpisode(card, season, episode); });
      return;
    }
    season = Number(season) || 1;
    episode = Number(episode) || 1;
    localSeasonsMerged(card, [season], function (map) {
      var seasonData = map[season];
      var found = null;
      if (seasonData && seasonData.episodes) {
        for (var i = 0; i < seasonData.episodes.length; i++) {
          if (Number(seasonData.episodes[i].episode_number) === episode) {
            found = seasonData.episodes[i];
            break;
          }
        }
      }
      if (!found || !found._local || !found._local.play_rel) {
        toast('Файл этой серии не найден', 5000);
        openLocalEpisodes(card, season);
        return;
      }
      var title = found.name || ('Серия ' + episode);
      var img = found.still_path ? Lampa.Api.img(found.still_path) : localCardImage(card);
      var playlist = buildLocalPlaylist(card, season, seasonData.episodes);
      var currentItem = null;
      for (var p = 0; p < playlist.length; p++) {
        if (Number(playlist[p].episode) === episode) {
          currentItem = playlist[p];
          break;
        }
      }
      localPrepareAndPlay('series', found._local.play_rel, {
        card: card,
        season: season,
        episode: episode,
        title: episode + ' / ' + title,
        fname: title,
        subtitle: 'Серия: ' + episode,
        air_date: found.air_date || '',
        img: img,
        timeline: localTimeline(card, season, episode, found._local.play_rel),
        seriesRel: (card && card._local && card._local.rel) || found._local.play_rel,
        sidecars: found._local.subtitles || [],
        playlist: playlist,
        playlistItem: currentItem
      }, token);
    });
  }

  function playLocalMovie(card, rel) {
    var local = card && card._local;
    var token = getToken();
    if (!token) {
      ensureAuth(function () { playLocalMovie(card, rel); });
      return;
    }
    var kind = (local && local.kind) || 'movies';
    getApi(
      '/library/subtitles?type=' + encodeURIComponent(kind) +
        '&name=' + encodeURIComponent(rel),
      token,
      function (err, data) {
        var sidecars = (!err && data && data.items) || (local && local.subtitles) || [];
        var title = (card && (card.title || card.name)) || (local && local.title) || '';
        localPrepareAndPlay(kind, rel, {
          card: card,
          title: title,
          fname: title,
          subtitle: (local && local.year) || '',
          img: localCardImage(card),
          timeline: localTimeline(card, null, null, rel),
          sidecars: sidecars
        }, token);
      },
      15000
    );
  }

  function localSeasonNumbers(card, localData) {
    var numbers = [];
    var seen = {};
    function add(value) {
      var number = Number(value) || 0;
      if (number > 0 && !seen[number]) {
        seen[number] = true;
        numbers.push(number);
      }
    }
    // Prefer the seasons that actually contain local files; fall back to the
    // card's season list when the library has not answered yet.
    var seasons = localData && localData.seasons;
    if (seasons && Object.keys(seasons).length) {
      Object.keys(seasons).forEach(function (key) { add(key); });
    } else {
      var list = (card && card.seasons) || [];
      for (var i = 0; i < list.length; i++) add(list[i] && list[i].season_number);
    }
    numbers.sort(function (a, b) { return a - b; });
    return numbers;
  }

  // Mirrors Lampa's native choiceSeason(): a plain list of "Сезон N" items.
  // It is shown before the episodes screen so a multi-season local series
  // does not silently jump to the newest season.
  function showLocalSeasonSelect(card, numbers) {
    if (!window.Lampa || !Lampa.Select || !Lampa.Select.show) return false;
    var label = (Lampa.Lang && Lampa.Lang.translate)
      ? Lampa.Lang.translate('torrent_serial_season')
      : 'Сезон';
    var current = numbers[numbers.length - 1];
    var items = numbers.slice().sort(function (a, b) { return b - a; }).map(function (number) {
      return {
        title: label + ' ' + number,
        season: number,
        selected: number === current
      };
    });
    Lampa.Select.show({
      title: label,
      items: items,
      onSelect: function (item) {
        try { Lampa.Controller.toggle('content'); } catch (e) {}
        openLocalEpisodes(card, item.season);
      },
      onBack: function () {
        try { Lampa.Controller.toggle('content'); } catch (e) {}
      }
    });
    return true;
  }

  function pushLocalEpisodes(card, numbers) {
    var season = numbers.length ? numbers[numbers.length - 1] : 1;
    Lampa.Activity.push({
      url: '',
      title: (card && (card.title || card.name)) || 'Серии',
      component: 'episodes',
      card: card,
      season: season,
      local_episodes: true,
      page: 1
    });
  }

  function openLocalEpisodes(card, season) {
    if (!window.Lampa || !Lampa.Activity) return;
    var number = Number(season) || 0;
    var local = card && card._local;
    if (!number && local && local.kind === 'series' && local.rel) {
      loadLocalSeasons(local.kind, local.rel, function (data) {
        var numbers = localSeasonNumbers(card, data);
        if (numbers.length > 1 && showLocalSeasonSelect(card, numbers)) return;
        pushLocalEpisodes(card, numbers);
      });
      return;
    }
    var numbers = localSeasonNumbers(card, null);
    if (!number && numbers.length > 1 && showLocalSeasonSelect(card, numbers)) return;
    if (number) {
      Lampa.Activity.push({
        url: '',
        title: (card && (card.title || card.name)) || 'Серии',
        component: 'episodes',
        card: card,
        season: number,
        local_episodes: true,
        page: 1
      });
      return;
    }
    pushLocalEpisodes(card, numbers);
  }

  function sameLocalCard(a, b) {
    if (!a || !b) return false;
    if (a === b) return true;
    return String(a.id || '') === String(b.id || '') &&
      String(a.source || '') === String(b.source || '');
  }

  function localNextEpisode(card, season, episode, callback) {
    var local = card && card._local;
    if (!local || local.kind !== 'series' || !local.rel) {
      callback(0, 0);
      return;
    }
    loadLocalSeasons(local.kind, local.rel, function (data) {
      var seasons = (data && data.seasons) || {};
      var numbers = Object.keys(seasons)
        .map(function (value) { return Number(value); })
        .filter(function (value) { return value > 0; })
        .sort(function (a, b) { return a - b; });
      function episodeNumbers(number) {
        var item = seasons[String(number)] || {};
        return (item.episodes || [])
          .map(function (entry) { return Number(entry.episode_number) || 0; })
          .filter(function (value) { return value > 0; })
          .sort(function (a, b) { return a - b; });
      }
      var current = episodeNumbers(season);
      var index = current.indexOf(Number(episode));
      if (index >= 0 && index + 1 < current.length) {
        callback(season, current[index + 1]);
        return;
      }
      for (var i = 0; i < numbers.length; i++) {
        if (numbers[i] <= season) continue;
        var next = episodeNumbers(numbers[i]);
        if (next.length) {
          callback(numbers[i], next[0]);
          return;
        }
      }
      callback(0, 0);
    });
  }

  function playLocalCard(card, context) {
    var local = card && card._local;
    if (!local) return;
    if (local.kind === 'series' && /^\d+$/.test(String(card.id || ''))) {
      var resumePoint = localResumeLookup('series', card.id);
      if (resumePoint) {
        if (resumePoint.season) local.season = Number(resumePoint.season) || local.season;
        if (resumePoint.episode) local.episode = Number(resumePoint.episode) || local.episode;
        if (resumePoint.series_rel || resumePoint.rel) {
          local.rel = resumePoint.series_rel || resumePoint.rel;
        }
      }
    }
    var token = getToken();
    if (!token) {
      ensureAuth(function () { playLocalCard(card, context); });
      return;
    }
    context = context || {};
    if (local.kind === 'series') {
      var captured = sameLocalCard(state.localEpisodeCard, card) ? state.localEpisode : null;
      var storedSeason = Number(local.season) || 0;
      var storedEpisode = Number(local.episode) || 0;
      var wantSeason = Number(context.season) ||
        (captured && Number(captured.season)) ||
        storedSeason || 0;
      // An explicit episode (episode list, history card, season card) always
      // wins over the automatic resume.
      if (context.episode) {
        playLocalEpisode(
          card,
          Number(context.season) || storedSeason || 1,
          Number(context.episode)
        );
        return;
      }
      if (captured && captured.season && captured.episode) {
        playLocalEpisode(card, captured.season, captured.episode);
        return;
      }
      // A concrete season without an episode means "show this season", not
      // "resume the last watched episode".
      if (context.season) {
        openLocalEpisodes(card, Number(context.season));
        return;
      }

      function finishSeries() {
        if (local.play_rel) {
          localPrepareAndPlay('series', local.play_rel, {
            card: card,
            season: Number(local.season) || 1,
            episode: Number(local.episode) || 1,
            title: card.title || card.name || local.title,
            fname: local.title || card.title || '',
            subtitle: local.episode ? ('Серия: ' + local.episode) : '',
            img: localCardImage(card),
            timeline: localTimeline(card, Number(local.season) || 1, Number(local.episode) || 1, local.play_rel),
            seriesRel: local.rel || local.play_rel,
            sidecars: local.subtitles || []
          }, token);
          return;
        }
        openLocalEpisodes(card, wantSeason || 0);
      }

      // Prefer the server copy: it survives a cleared browser cache and is
      // shared by the TV, phone and desktop app.  Fall back to the local
      // localStorage episode when the server has nothing yet.
      var seriesRel = local.rel || '';
      if (seriesRel) {
        localProgressGet('series', seriesRel, function (progress) {
          var progressSeason = Number(progress && progress.season) || 0;
          var progressEpisode = Number(progress && progress.episode) || 0;
          var percent = Number(progress && progress.percent) || 0;
          if (!progressSeason || !progressEpisode) {
            progressSeason = storedSeason;
            progressEpisode = storedEpisode;
          }
          if (!progressSeason || !progressEpisode) {
            finishSeries();
            return;
          }
          if (percent >= 90) {
            // Finished episode: continue with the next one instead of
            // replaying the credits.
            localNextEpisode(card, progressSeason, progressEpisode, function (nextSeason, nextEpisode) {
              if (nextSeason && nextEpisode) {
                playLocalEpisode(card, nextSeason, nextEpisode);
              } else {
                openLocalEpisodes(card, progressSeason);
              }
            });
            return;
          }
          playLocalEpisode(card, progressSeason, progressEpisode);
        });
        return;
      }
      finishSeries();
      return;
    }
    if (local.play_rel) {
      playLocalMovie(card, local.play_rel);
      return;
    }
    openLibraryBrowse('movies', {
      rel: local.rel,
      name: local.name || local.title
    });
  }

  function startLibrarySeasonDownload(kind, rel, season) {
    var card = librarySeriesCard(kind, rel);
    var payload = {
      magnet: '',
      title: card.title,
      file: '',
      season: season,
      episode: null,
      scope: 'season',
      card: {
        title: card.title,
        name: card.name,
        original_title: card.original_title,
        original_name: card.original_name,
        first_air_date: card.first_air_date,
        release_date: card.release_date,
        media_type: 'tv'
      }
    };
    startSeasonDownload(payload, card, season);
  }

  function chooseLibrarySeason(kind, item, token) {
    getApi(
      '/library/browse?type=' + encodeURIComponent(kind) +
        '&path=' + encodeURIComponent(item.rel || ''),
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось прочитать сезоны: ' + (err.message || 'ошибка'), 6000);
          return;
        }
        var seen = {};
        var seasons = [];
        var items = (data && data.items) || [];
        for (var i = 0; i < items.length; i++) {
          if (!items[i].is_dir) continue;
          var match = String(items[i].name || '').match(/^(?:season|сезон)\s*(\d+)/i);
          if (!match) continue;
          var number = parseInt(match[1], 10);
          if (number > 0 && !seen[number]) {
            seen[number] = true;
            seasons.push(number);
          }
        }
        seasons.sort(function (a, b) { return a - b; });
        if (!seasons.length) {
          toast('Сезоны не найдены', 5000);
          return;
        }
        var options = [];
        for (var j = 0; j < seasons.length; j++) {
          options.push({
            title: 'Сезон ' + seasons[j],
            subtitle: 'Скачать все серии сезона ' + seasons[j],
            season: seasons[j]
          });
        }
        showSelect('Скачать весь сезон', options, function (choice) {
          if (!choice || !choice.season) return;
          startLibrarySeasonDownload(kind, item.rel, choice.season);
        });
      }
    );
  }

  function identifyLibraryItem(kind, item, targetType, title, year, tmdb, imdb, token) {
    toast('Определяю заново…', 4000);
    api(
      '/library/identify',
      {
        type: kind,
        name: item.rel,
        target_type: targetType,
        title: title,
        year: year,
        tmdb_id: tmdb,
        imdb_id: imdb
      },
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось определить: ' + (err.message || 'ошибка'), 7000);
          return;
        }
        var result = (data && data.result) || {};
        var label = (result.title || title) + (result.year ? ' (' + result.year + ')' : '');
        toast('Готово: ' + label, 5000);
        refreshLibrary();

        if (result.type !== kind) {
          try { Lampa.Activity.backward(); } catch (e) {}
          setTimeout(function () {
            if (result.name) {
              openLibraryBrowse(result.type, {
                name: result.name,
                rel: result.name,
                is_dir: true
              });
            }
          }, 450);
          return;
        }

        var rel = String(result.name || '');
        var parent = rel.indexOf('/') >= 0 ? rel.slice(0, rel.lastIndexOf('/')) : '';
        if (browseNavigate) browseNavigate(parent);
        else refreshBrowse();
      },
      180000
    );
  }

  /**
   * Search TMDB and hand back its grouped results.  Lampa's source already
   * handles the API key, language and caching, so the catalogue is exactly
   * the one the rest of the app uses.
   */
  function tmdbSearch(query, callback) {
    var finished = false;
    var timer = null;

    function finish(groups) {
      if (finished) return;
      finished = true;
      if (timer) clearTimeout(timer);
      callback(groups || []);
    }

    try {
      var tmdb = window.Lampa && Lampa.Api && Lampa.Api.sources && Lampa.Api.sources.tmdb;
      if (!tmdb || !tmdb.search) return finish([]);
      tmdb.search({ query: String(query || '') }, finish);
      timer = setTimeout(function () { finish([]); }, 15000);
    } catch (e) {
      finish([]);
    }
  }

  // Accept a raw TMDB id, an IMDB id, a TMDB/IMDB URL, or "tmdb:123".
  // ``numericIsId`` is true only when the dialog explicitly asks for an id;
  // in a title search a number such as "1917" must remain a title.
  function parseMediaIdentifier(value, numericIsId) {
    var text = String(value || '').trim();
    var result = { tmdb: '', imdb: '', kind: '', query: text, explicitId: false };
    if (!text) return result;
    var urlTmdb = text.match(/(?:themoviedb\.org|tmdb\.org)\/(movie|tv)\/(\d+)/i);
    if (urlTmdb) {
      result.kind = urlTmdb[1].toLowerCase() === 'tv' ? 'series' : 'movies';
      result.tmdb = urlTmdb[2];
    }
    var prefixed = text.match(/^tmdb\s*[:\-]?\s*(\d+)$/i);
    if (prefixed) result.tmdb = prefixed[1];
    var urlImdb = text.match(/(?:imdb\.com\/title\/|^)(tt\d{5,10})$/i);
    if (urlImdb) result.imdb = urlImdb[1].toLowerCase();
    var imdbAny = text.match(/\b(tt\d{5,10})\b/i);
    if (imdbAny) result.imdb = imdbAny[1].toLowerCase();
    if (!result.tmdb && !result.imdb && numericIsId && /^\d{1,9}$/.test(text)) {
      result.tmdb = text;
    }
    result.explicitId = Boolean(result.tmdb || result.imdb);
    if (result.explicitId) result.query = '';
    return result;
  }

  function tmdbGet(method, callback) {
    var finished = false;
    var timer = null;
    function finish(err, json) {
      if (finished) return;
      finished = true;
      if (timer) clearTimeout(timer);
      callback(err, json);
    }
    try {
      var tmdb = window.Lampa && Lampa.Api && Lampa.Api.sources && Lampa.Api.sources.tmdb;
      if (!tmdb || !tmdb.get) {
        finish(new Error('TMDB недоступен'));
        return;
      }
      tmdb.get(
        method,
        {},
        function (json) { finish(null, json || {}); },
        function () { finish(new Error('не найдено')); }
      );
      timer = setTimeout(function () { finish(new Error('таймаут TMDB')); }, 15000);
    } catch (e) {
      finish(new Error('TMDB недоступен'));
    }
  }

  function resolveMediaIdentifier(parsed, preferredKind, callback) {
    var preferredMethod = parsed && parsed.kind
      ? (parsed.kind === 'series' ? 'tv' : 'movie')
      : (preferredKind === 'series' ? 'tv' : 'movie');
    var otherMethod = preferredMethod === 'tv' ? 'movie' : 'tv';

    function done(json, method, tmdb, imdb) {
      if (!json || (!json.title && !json.name && !json.id)) {
        callback(new Error('не найдено в TMDB'));
        return;
      }
      var title = json.title || json.name || '';
      var original = json.original_title || json.original_name || '';
      var year = String(json.release_date || json.first_air_date || '').slice(0, 4);
      callback(null, {
        kind: method === 'tv' ? 'series' : 'movies',
        tmdb: String(json.id || tmdb || ''),
        imdb: imdb || parsed.imdb || '',
        title: title,
        original: original,
        year: year
      });
    }

    if (parsed.tmdb) {
      var id = parsed.tmdb;
      tmdbGet(preferredMethod + '/' + id, function (err, json) {
        if (!err && json) {
          done(json, preferredMethod, id);
          return;
        }
        tmdbGet(otherMethod + '/' + id, function (err2, json2) {
          if (!err2 && json2) {
            done(json2, otherMethod, id);
            return;
          }
          callback(new Error('TMDB ID ' + id + ' не найден'));
        });
      });
      return;
    }

    if (parsed.imdb) {
      tmdbGet('find/' + encodeURIComponent(parsed.imdb) + '?external_source=imdb_id', function (err, json) {
        if (err || !json) {
          callback(new Error('IMDB ID ' + parsed.imdb + ' не найден'));
          return;
        }
        var movies = json.movie_results || [];
        var tv = json.tv_results || [];
        var useTv = preferredKind === 'series' ? tv.length > 0 : (movies.length === 0 && tv.length > 0);
        var list = useTv ? tv : movies;
        var method = useTv ? 'tv' : 'movie';
        if (!list.length) {
          list = tv.length ? tv : movies;
          method = tv.length && !movies.length ? 'tv' : 'movie';
        }
        if (!list.length) {
          callback(new Error('IMDB ID ' + parsed.imdb + ' не найден'));
          return;
        }
        done(list[0], method, list[0].id, parsed.imdb);
      });
      return;
    }

    callback(new Error('введите TMDB или IMDB ID'));
  }

  function identifyByIdentifier(kind, item, value, token) {
    var parsed = parseMediaIdentifier(value, true);
    if (!parsed.tmdb && !parsed.imdb) return false;
    showEntryStatus('Ищу в TMDB…');
    resolveMediaIdentifier(parsed, kind, function (err, result) {
      hideEntryStatus();
      if (err || !result || !result.title) {
        toast('Не удалось найти: ' + ((err && err.message) || 'не найдено'), 6000);
        return;
      }
      identifyLibraryItem(
        kind,
        item,
        result.kind,
        result.title,
        result.year,
        result.tmdb,
        result.imdb,
        token
      );
    });
    return true;
  }


  function manualIdentifyFlow(kind, item, parts, token) {
    var options = [
      { title: 'Фильм', subtitle: 'Один фильм в папке', value: 'movies' },
      { title: 'Сериал', subtitle: 'Сезоны и серии', value: 'series' },
      { title: 'Назад', value: '' }
    ];
    showSelect('Тип видео', options, function (choice) {
      if (!choice || !choice.value) return;
      var targetType = choice.value;
      var knownId = parts.tmdbid || parts.imdbid || item.tmdbid || item.imdbid || '';

      function askTitle(parsed) {
        promptText('Название', parts.title || item.name, function (title) {
          promptOptionalText('Год', parts.year || item.year || '', function (year) {
            identifyLibraryItem(
              kind,
              item,
              targetType,
              title,
              year,
              (parsed && parsed.tmdb) || '',
              (parsed && parsed.imdb) || '',
              token
            );
          });
        });
      }

      promptOptionalText('TMDB / IMDB ID или ссылка (если есть)', knownId, function (value) {
        var parsed = parseMediaIdentifier(value, true);
        if (!parsed.tmdb && !parsed.imdb) {
          askTitle(parsed);
          return;
        }
        showEntryStatus('Ищу в TMDB…');
        resolveMediaIdentifier(parsed, targetType, function (err, result) {
          hideEntryStatus();
          if (!err && result && result.title) {
            identifyLibraryItem(
              kind,
              item,
              result.kind,
              result.title,
              result.year,
              result.tmdb,
              result.imdb,
              token
            );
            return;
          }
          // The id was valid-looking but TMDB did not answer: keep the id
          // and let the user confirm the title/year manually instead of
          // starting the whole flow over.
          toast('ID не найден, введите название вручную', 5000);
          askTitle(parsed);
        });
      });
    });
  }

  function openIdentifyCatalogue(kind, item, parts, query, token, immediate) {
    function run(searchQuery) {
      searchQuery = String(searchQuery || '').trim();
      if (!searchQuery) return;
      var direct = parseMediaIdentifier(searchQuery, false);
      if (direct.explicitId) {
        identifyByIdentifier(kind, item, searchQuery, token);
        return;
      }

      toast('Ищу в каталоге…', 3000);
      tmdbSearch(searchQuery, function (groups) {
        var items = [];
        var seen = {};

        for (var g = 0; g < groups.length; g++) {
          var group = groups[g] || {};
          var type = String(group.type || '');
          if (type !== 'movie' && type !== 'tv') continue;
          var results = group.results || [];
          for (var i = 0; i < results.length; i++) {
            var result = results[i] || {};
            var name = result.title || result.name || '';
            if (!name) continue;
            var tmdb = String(result.id || '');
            var key = type + ':' + tmdb;
            if (!tmdb || seen[key]) continue;
            seen[key] = true;

            var original = result.original_title || result.original_name || '';
            var date = String(result.release_date || result.first_air_date || '');
            var year = date.slice(0, 4);
            var meta = [];
            if (original && original !== name) meta.push(original);
            meta.push(type === 'tv' ? 'сериал' : 'фильм');
            if (year) meta.push(year);

            var poster = '';
            try {
              if (result.poster_path && Lampa.Api && Lampa.Api.img) {
                poster = Lampa.Api.img(result.poster_path, 'w200');
              }
            } catch (e) {}

            items.push({
              title: name + (year ? ' (' + year + ')' : ''),
              subtitle: meta.join(' · '),
              name: name,
              year: year,
              tmdb: tmdb,
              poster: poster,
              targetType: type === 'tv' ? 'series' : 'movies'
            });
          }
        }

        items.push({
          title: 'Искать снова…',
          subtitle: 'Другое название или оригинальное имя',
          action: 'again'
        });
        items.push({
          title: 'Ввести вручную…',
          subtitle: 'Название, год и идентификаторы',
          action: 'manual'
        });
        items.push({ title: 'Отмена', action: 'cancel' });

        function drawCatalogueItem(dom, data) {
          if (!data || !data.poster) return;
          try {
            var poster = $('<img alt="">').attr('src', data.poster).css({
              width: '2.8em',
              height: '4.2em',
              objectFit: 'cover',
              borderRadius: '0.25em',
              float: 'left',
              marginRight: '1em'
            });
            dom.prepend(poster);
          } catch (e) {}
        }

        showSelect(
          items.length > 3 ? 'Каталог: ' + searchQuery : 'Ничего не найдено: ' + searchQuery,
          items,
          function (choice) {
            if (!choice || choice.action === 'cancel') return;
            if (choice.action === 'again') {
              openIdentifyCatalogue(kind, item, parts, searchQuery, token);
              return;
            }
            if (choice.action === 'manual') {
              manualIdentifyFlow(kind, item, parts, token);
              return;
            }
            if (!choice.tmdb) return;
            identifyLibraryItem(
              kind,
              item,
              choice.targetType,
              choice.name,
              choice.year,
              choice.tmdb,
              '',
              token
            );
          },
          null,
          drawCatalogueItem
        );
      });
    }
    if (immediate) {
      run(query);
      return;
    }
    promptText('Название, TMDB/IMDB ID или ссылка', query, run);
  }

  function startIdentifyFlow(kind, item) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { startIdentifyFlow(kind, item); });
      return;
    }
    var parts = libraryNameParts(item.title || item.name);
    var known = parts.tmdbid || parts.imdbid || item.tmdbid || item.imdbid || '';
    var options = [
      {
        title: 'Ввести TMDB / IMDB ID или ссылку',
        subtitle: known ? ('сейчас: ' + known) : 'самый быстрый способ, без пошагового выбора',
        action: 'id'
      },
      {
        title: 'Искать по названию',
        subtitle: parts.title || item.name || 'каталог TMDB с постерами',
        action: 'search'
      },
      {
        title: 'Ввести вручную',
        subtitle: 'название, год и тип',
        action: 'manual'
      },
      { title: 'Отмена', action: 'cancel' }
    ];
    showSelect('Определить заново', options, function (choice) {
      if (!choice || choice.action === 'cancel') return;
      if (choice.action === 'id') {
        promptText('TMDB ID, IMDB ID или ссылка', known, function (value) {
          if (!identifyByIdentifier(kind, item, value, token)) {
            toast('Не похоже на ID — ищу по названию', 3500);
            openIdentifyCatalogue(kind, item, parts, value, token, true);
          }
        });
        return;
      }
      if (choice.action === 'search') {
        openIdentifyCatalogue(kind, item, parts, parts.title || item.name, token);
        return;
      }
      if (choice.action === 'manual') {
        manualIdentifyFlow(kind, item, parts, token);
      }
    });
  }

  function attachLibrarySubtitle(kind, item) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { attachLibrarySubtitle(kind, item); });
      return;
    }
    if (!item || item.kind !== 'video') {
      toast('Сначала выберите видеофайл', 4000);
      return;
    }
    getApi(
      '/library/subtitles?type=' + encodeURIComponent(kind) +
        '&name=' + encodeURIComponent(item.rel),
      token,
      function (err, data) {
        if (err) {
          toast('Не удалось прочитать субтитры: ' + (err.message || 'ошибка'), 6000);
          return;
        }
        var files = (data && data.items) || [];
        if (!files.length) {
          toast('В этой папке нет файлов субтитров', 5000);
          return;
        }
        var options = [];
        for (var i = 0; i < files.length; i++) {
          options.push({
            title: files[i].name,
            subtitle: files[i].label,
            rel: files[i].rel,
            lang: files[i].lang || ''
          });
        }
        showSelect('Прикрепить субтитры', options, function (choice) {
          if (!choice || !choice.rel) return;
          api(
            '/library/attach_subtitle',
            {
              type: kind,
              name: item.rel,
              subtitle: choice.rel,
              lang: choice.lang
            },
            token,
            function (err2) {
              if (err2) {
                toast('Не удалось прикрепить: ' + (err2.message || 'ошибка'), 6000);
                return;
              }
              toast('Субтитры прикреплены', 4000);
              refreshAfterLibraryChange({ action: 'subtitle', kind: kind, rel: item.rel });
            }
          );
        });
      }
    );
  }

  function openLibraryActions(kind, item) {
    var token = getToken();
    if (!token) {
      ensureAuth(function () { openLibraryActions(kind, item); });
      return;
    }
    var other = kind === 'series' ? 'movies' : 'series';
    var season = librarySeasonNumber(kind, item);
    var collection = Boolean(item.collection);
    var playable = Boolean(item.play_rel || item.kind === 'video');
    var watchEntry = libraryWatchEntry(kind, item);
    var actions = [];

    if (!collection && watchEntry && Number(watchEntry.percent) > 0) {
      actions.push({
        title: kind === 'series'
          ? (Number(watchEntry.percent) >= 90 ? 'Следующая серия' : 'Продолжить')
          : (Number(watchEntry.percent) >= 90 ? 'Смотреть снова' : 'Продолжить'),
        subtitle: libraryWatchLabel(watchEntry) || 'с сохранённого места',
        action: 'continue'
      });
    }
    // A visible folder is a container, not a title: it has no card, poster
    // metadata, seasons or autoplay preferences.  Only browsing and file
    // management make sense for it.
    if (!collection) {
      actions.push({
        title: 'Открыть карточку',
        subtitle: 'Описание, файлы и запуск',
        action: 'full'
      });
    }
    if (item.is_dir) {
      actions.push({
        title: 'Открыть содержимое',
        subtitle: 'Показать файлы в папке',
        action: 'browse'
      });
    }
    if (!collection && playable) {
      actions.push({
        title: 'Смотреть',
        subtitle: 'Прямое воспроизведение с сервера',
        action: 'play'
      });
    }
    if (!collection && kind === 'series' && season > 0) {
      actions.push({
        title: 'Скачать весь сезон ' + season,
        subtitle: 'Все серии сезона ' + season,
        action: 'season'
      });
    } else if (!collection && kind === 'series' && item.is_dir) {
      actions.push({
        title: 'Скачать весь сезон…',
        subtitle: 'Выбрать сезон',
        action: 'choose_season'
      });
    }
    if (!collection && kind === 'series' && item.is_dir && !season) {
      actions.push({
        title: 'Создать папку сезона…',
        subtitle: 'Season 01, Season 02 и т.д.',
        action: 'make_season'
      });
      actions.push({
        title: 'Разложить серии по сезонам',
        subtitle: 'Переместить файлы в Season NN',
        action: 'organize_seasons'
      });
    }
    if (!collection) {
      actions.push({
        title: 'Определить заново…',
        subtitle: 'Это другой фильм или сериал',
        action: 'identify'
      });
    }
    if (!collection && item.kind === 'video') {
      actions.push({
        title: 'Прикрепить субтитры…',
        subtitle: 'Выбрать файл субтитров из папки',
        action: 'subtitle'
      });
    }
    if (!collection) {
      actions.push({
        title: kind === 'series' ? 'Переименовать все серии…' : 'Переименовать по шаблону…',
        subtitle: 'Папка и файлы по формату Jellyfin',
        action: 'rename_media'
      });
    }
    if (item.is_dir || item.kind === 'video') {
      actions.push({
        title: 'Объединить в одну папку…',
        subtitle: 'Отметить несколько папок или серий',
        action: 'merge'
      });
    }
    actions.push({ title: 'Переместить в папку…', action: 'move' });
    actions.push({
      title: item.is_dir ? 'Переименовать папку…' : 'Переименовать файл…',
      action: 'rename'
    });
    if (!collection) {
      actions.push({
        title: 'Переместить в ' + libraryRootName(other),
        subtitle: 'Сменить тип медиатеки',
        action: 'retype'
      });
      actions.push({
        title: kind === 'series' ? 'Автозапуск сериала…' : 'Настройки автозапуска…',
        subtitle: kind === 'series'
          ? 'Своя озвучка, качество и включение'
          : 'Озвучка, качество и приоритет поиска',
        action: 'autoplay'
      });
    }
    actions.push({
      title: 'Удалить',
      subtitle: 'Файлы будут удалены с диска',
      action: 'delete'
    });

    showSelect(
      item.name,
      actions,
      function (choice) {
        if (!choice) return;
        if (choice.action === 'continue') {
          var continueCard = libraryPlayCard(kind, item);
          playLocalCard(continueCard, {});
          return;
        }
        if (choice.action === 'full') {
          openLibraryFull(kind, item);
          return;
        }
        if (choice.action === 'browse') {
          openLibraryBrowse(kind, item);
          return;
        }
        if (choice.action === 'play') {
          var playCard = libraryPlayCard(kind, item);
          if (item.kind === 'video' || item.play_rel) playLocalCard(playCard, {});
          else openLibraryFull(kind, item);
          return;
        }
        if (choice.action === 'season') {
          startLibrarySeasonDownload(kind, item.rel, season);
          return;
        }
        if (choice.action === 'choose_season') {
          chooseLibrarySeason(kind, item, token);
          return;
        }
        if (choice.action === 'make_season') {
          promptText('Номер сезона', '', function (value) {
            var number = parseInt(String(value || '').replace(/\D/g, ''), 10);
            if (!number || number <= 0) return;
            mkdirLibraryFolder(
              kind,
              item.rel || '',
              'Season ' + pad(number),
              function () {
                refreshAfterLibraryChange({ action: 'mkdir', kind: kind, rel: item.rel });
              }
            );
          });
          return;
        }
        if (choice.action === 'organize_seasons') {
          api(
            '/library/organize_seasons',
            { type: 'series', name: item.rel },
            token,
            function (err, data) {
              if (err) {
                toast('Не удалось разложить: ' + (err.message || 'ошибка'), 6000);
                return;
              }
              var moved = Number(data && data.result && data.result.moved) || 0;
              toast(moved ? ('Перенесено серий: ' + moved) : 'Все серии уже в папках сезонов', 4000);
              refreshAfterLibraryChange({ action: 'organize', kind: kind, rel: item.rel });
            }
          );
          return;
        }
        if (choice.action === 'identify') {
          startIdentifyFlow(kind, item);
          return;
        }
        if (choice.action === 'autoplay') {
          if (kind === 'series') openTitleAutoplaySettings('series', item);
          else openAutoplaySettings();
          return;
        }
        if (choice.action === 'subtitle') {
          attachLibrarySubtitle(kind, item);
          return;
        }
        if (choice.action === 'rename_media') {
          startRenameFlow(kind, item);
          return;
        }
        if (choice.action === 'merge') {
          mergeLibraryFolders(kind, item, token);
          return;
        }
        if (choice.action === 'move') {
          chooseLibraryFolder(kind, item.is_dir ? item.rel : '', function (folder) {
            var parentRel = item.parent !== undefined
              ? String(item.parent || '')
              : libraryFolderParent(item.rel);
            chooseMoveMode(folder, Boolean(item.is_dir), item.is_dir ? parentRel : undefined, function (mode) {
              if (mode === 'contents') {
                gatherLibraryItems(kind, folder, [item.rel], token, function () {
                  refreshAfterLibraryChange({ action: 'move', kind: kind, rel: item.rel });
                });
                return;
              }
              api(
                '/library/move',
                {
                  type: kind,
                  name: item.rel,
                  target_type: kind,
                  target_folder: folder
                },
                token,
                function (err) {
                  if (err) {
                    toast('Не удалось переместить: ' + (err.message || 'ошибка'), 6000);
                    return;
                  }
                  toast('Перемещено', 3000);
                  refreshAfterLibraryChange({ action: 'move', kind: kind, rel: item.rel });
                }
              );
            });
          });
          return;
        }
        if (choice.action === 'rename') {
          promptText('Новое имя', item.name, function (name) {
            if (name === item.name) return;
            api('/library/rename', { type: kind, name: item.rel, new_name: name }, token, function (err) {
              if (err) {
                toast('Не удалось переименовать: ' + (err.message || 'ошибка'), 6000);
                return;
              }
              toast('Переименовано', 3000);
              refreshAfterLibraryChange({ action: 'rename', kind: kind, rel: item.rel });
            });
          });
          return;
        }
        if (choice.action === 'retype') {
          showConfirm(
            'Переместить в ' + libraryRootName(other),
            '«' + item.name + '» будет перенесён в раздел ' + libraryRootName(other) + '.',
            'Переместить',
            function () {
              api(
                '/library/move',
                {
                  type: kind,
                  name: item.rel,
                  target_type: other,
                  target_folder: ''
                },
                token,
                function (err) {
                  if (err) {
                    toast('Не удалось: ' + (err.message || 'ошибка'), 7000);
                    return;
                  }
                  toast('Перенесено в ' + libraryRootName(other), 4000);
                  refreshAfterLibraryChange({ action: 'retype', kind: kind, rel: item.rel });
                }
              );
            }
          );
          return;
        }
        if (choice.action === 'delete') {
          showConfirm(
            'Удалить безвозвратно',
            '«' + item.name + '» и все файлы внутри будут удалены. Это действие нельзя отменить.',
            'Удалить',
            function () {
              api(
                '/library/delete',
                { type: kind, name: item.rel, confirm: 'DELETE' },
                token,
                function (err) {
                  if (err) {
                    toast('Не удалось удалить: ' + (err.message || 'ошибка'), 6000);
                    return;
                  }
                  toast('Удалено', 3000);
                  refreshAfterLibraryChange({ action: 'delete', kind: kind, rel: item.rel });
                }
              );
            }
          );
        }
      }
    );
  }

  function LibraryComponent(object) {
    var scroll = new Lampa.Scroll({ mask: true, over: true, step: 220 });
    var html = $('<div class="media-downloads media-library"></div>');
    var head = $('<div class="media-downloads__head"></div>');
    var title = $('<div class="media-downloads__title">Медиатека</div>');
    var hint = $('<div class="media-downloads__hint">фильмы и сериалы</div>');
    var list = $('<div class="media-dl-list"></div>');
    var top = $('<div class="media-lib-top"></div>');
    var diskBlock = $('<div class="media-lib-disk"></div>');
    var sections = { movies: [], series: [] };
    var disk = null;
    var usage = {};
    var last = null;
    var selectedKey = '';
    var timer = null;
    var loading = false;
    var lastSignature = '';

    head.append(title).append(hint);
    top.append(head).append(diskBlock);
    scroll.append(list);
    scroll.minus(top[0]);
    html.append(top).append(scroll.render());

    function renderDisk() {
      diskBlock.empty();
      if (!disk) return;
      var total = Number(disk.total) || 0;
      var used = Number(disk.used) || 0;
      var free = Number(disk.free) || 0;
      var percent = total > 0 ? Math.min(100, Math.round((used / total) * 100)) : 0;

      var line = $('<div class="media-lib-disk__line"></div>');
      line.append($('<div class="media-lib-disk__caption"></div>').text('Диск'));
      var bar = $('<div class="media-lib-disk__bar"></div>');
      bar.append($('<i class="media-lib-disk__fill"></i>').css('width', percent + '%'));
      line.append(bar);
      line.append(
        $('<div class="media-lib-disk__text"></div>').text(
          'занято ' + mediaBytes(used) + ' из ' + mediaBytes(total) + ' · свободно ' + mediaBytes(free)
        )
      );
      diskBlock.append(line);

      var cats = $('<div class="media-lib-disk__cats"></div>');
      cats.append($('<span class="media-lib-disk__cat"></span>').text('Фильмы · ' + mediaBytes(usage.movies || 0)));
      cats.append($('<span class="media-lib-disk__cat"></span>').text('Сериалы · ' + mediaBytes(usage.series || 0)));
      cats.append($('<span class="media-lib-disk__cat"></span>').text('Медиатека · ' + mediaBytes(disk.library || 0)));
      diskBlock.append(cats);
    }

    function setHint(text) {
      hint.text(text);
    }

    function isActiveScreen() {
      try {
        var active = Lampa.Activity.active();
        return !!(active && active.component === LIBRARY_COMPONENT);
      } catch (e) {
        return false;
      }
    }

    function focusTarget(target) {
      if (!target) return;
      var element = target.jquery ? target[0] : target;
      if (!element) return;
      last = element;
      try { Lampa.Controller.focus(element); } catch (e) {}
      try { scroll.update($(element)); } catch (e) {}
    }

    function libraryColumns() {
      var grid = list.find('.media-lib-grid')[0];
      if (!grid) return 1;
      var style = window.getComputedStyle ? window.getComputedStyle(grid) : null;
      var columns = style && style.gridTemplateColumns
        ? style.gridTemplateColumns.split(' ').filter(Boolean).length
        : 1;
      return Math.max(1, columns);
    }

    function moveFocus(delta) {
      var items = list.find('.media-poster');
      if (!items.length) return;
      var current = last ? items.index(last) : -1;
      if (current < 0) current = 0;
      var next = current + delta;
      if (next < 0) {
        try { Lampa.Controller.toggle('head'); } catch (e) {}
        return;
      }
      if (next >= items.length) return;
      focusTarget(items.get(next));
    }

    function moveColumn(delta) {
      var items = list.find('.media-poster');
      if (!items.length) return;
      var current = last ? items.index(last) : -1;
      if (current < 0) current = 0;
      var next = current + delta * libraryColumns();
      if (next < 0) {
        try { Lampa.Controller.toggle('head'); } catch (e) {}
        return;
      }
      if (next >= items.length) return;
      focusTarget(items.get(next));
    }

    function renderAuthNeeded() {
      list.empty();
      sections = { movies: [], series: [] };
      selectedKey = '';
      var box = $('<div class="media-dl-empty"></div>');
      box.append($('<div class="media-dl-empty__title"></div>').text('Нужен PIN'));
      box.append($('<div class="media-dl-empty__text"></div>').text('Введите PIN, чтобы управлять медиатекой.'));
      var button = $('<div class="button selector media-dl-auth">Ввести PIN</div>');
      button.on('hover:enter', function () { ensureAuth(function () { load(); }); });
      box.append(button);
      list.append(box);
      last = button[0];
      setHint('доступ по PIN');
      if (isActiveScreen() && controllerName() === 'content') focusTarget(button[0]);
    }

    function buildAddFolder(kind) {
      var tile = $('<div class="media-poster media-lib-add selector"></div>');
      var art = $('<div class="media-poster__art"></div>');
      art.append($('<div class="media-poster__plus"></div>').text('＋'));
      tile.append(art);
      tile.append($('<div class="media-poster__title"></div>').text('Новая папка'));
      tile.append($('<div class="media-poster__sub"></div>').text(libraryRootName(kind)));
      tile.on('hover:focus', function () {
        last = this;
        try { scroll.update($(this)); } catch (e) {}
      });
      tile.on('hover:enter', function () { createFolder(kind); });
      return tile;
    }

    function buildLibraryItem(kind, item) {
      var tile = $('<div class="media-poster selector"></div>')
        .attr('data-key', kind + ':' + item.rel);
      var art = $('<div class="media-poster__art"></div>');
      art.append(
        $('<div class="media-poster__initials"></div>').text(
          libraryInitials(item.title || item.name)
        )
      );
      var img = $('<img alt="">');
      art.append(img);
      var watchEntry = libraryWatchEntry(kind, item);
      if (watchEntry && Number(watchEntry.percent) > 0) {
        var progress = $('<div class="media-poster__progress"></div>');
        progress.append(
          $('<i></i>').css('width', Math.min(100, Math.max(2, Number(watchEntry.percent) || 0)) + '%')
        );
        art.append(progress);
      }
      art.append(
        $('<div class="media-poster__badge"></div>').text(
          item.collection ? 'Папка' : (item.is_dir ? (kind === 'series' ? 'Сериал' : 'Фильм') : 'Файл')
        )
      );
      tile.append(art);

      var title = $('<div class="media-poster__title"></div>')
        .text(item.title || item.name);
      tile.append(title);

      var extra = [];
      var watchLabel = libraryWatchLabel(watchEntry);
      if (watchLabel) extra.push(watchLabel);
      if (item.videos && item.videos > 1) {
        extra.push(item.videos + ' ' + plural(item.videos, 'файл', 'файла', 'файлов'));
      } else if (item.size) {
        extra.push(mediaBytes(item.size));
      }
      var sub = $('<div class="media-poster__sub"></div>')
        .attr('data-extra', extra.join(' · '))
        .text([item.year, extra.join(' · ')].filter(Boolean).join(' · '));
      tile.append(sub);

      // A user folder has no TMDB identity; resolving one by its name would
      // put a random film poster on it and rename the tile.
      if (!item.collection) libraryPosterApply(kind, item, img, title, sub);
      tile.on('hover:focus', function () {
        last = this;
        selectedKey = kind + ':' + item.rel;
        try { scroll.update($(this)); } catch (e) {}
      });
      tile.on('hover:enter', function () {
        openLibraryFull(kind, item);
      });
      tile.on('hover:long', function () {
        openLibraryActions(kind, item);
      });
      tile.on('contextmenu', function (event) {
        event.preventDefault();
        openLibraryActions(kind, item);
      });
      return tile;
    }

    function createFolder(kind) {
      createLibraryFolder(kind, '', function () { load(); });
    }

    function renderList() {
      list.empty();
      var total = 0;
      var kinds = ['movies', 'series'];
      for (var k = 0; k < kinds.length; k++) {
        var kind = kinds[k];
        var items = sections[kind] || [];
        total += items.length;
        var section = $('<div class="media-lib-section"></div>');
        section.append(
          $('<div class="media-lib-section__title"></div>').text(
            kind === 'movies' ? 'Фильмы' : 'Сериалы'
          )
        );
        var sectionSize = Number(usage && usage[kind]) || 0;
        section.append(
          $('<div class="media-lib-section__count"></div>').text(
            String(items.length) + (sectionSize > 0 ? ' · ' + mediaBytes(sectionSize) : '')
          )
        );
        list.append(section);

        var grid = $('<div class="media-lib-grid"></div>');
        grid.append(buildAddFolder(kind));
        if (!items.length) {
          grid.append($('<div class="media-lib-empty"></div>').text('Пока пусто'));
        } else {
          for (var i = 0; i < items.length; i++) {
            grid.append(buildLibraryItem(kind, items[i]));
          }
        }
        list.append(grid);
      }

      var target = null;
      if (selectedKey) {
        target = list.find('.media-poster[data-key="' + selectedKey + '"]')[0] || null;
      }
      if (!target) target = list.find('.media-poster')[0] || null;
      if (target) {
        last = target;
        if (isActiveScreen() && controllerName() === 'content') focusTarget(target);
      }
      setHint(total + ' ' + plural(total, 'элемент', 'элемента', 'элементов') + ' · Enter — открыть, долгое нажатие — действия');
    }

    function load() {
      if (loading) return;
      var token = getToken();
      if (!token) {
        renderAuthNeeded();
        return;
      }
      loading = true;
      setHint('обновление…');
      getApi('/library', token, function (err, data) {
        loading = false;
        if (err) {
          if (err.status === 401) {
            clearToken();
            renderAuthNeeded();
            return;
          }
          setHint('не удалось обновить: ' + (err.message || 'сеть'));
          return;
        }
        sections = (data && data.sections) || { movies: [], series: [] };
        librarySectionsCache = sections;
        libraryWatch = (data && data.watch) || { movies: {}, series: {} };
        disk = (data && data.disk) || null;
        usage = (data && data.usage) || {};
        renderDisk();
        var signature = JSON.stringify(sections);
        if (signature === lastSignature && list.children().length) {
          var count = (sections.movies || []).length + (sections.series || []).length;
          setHint(count + ' ' + plural(count, 'элемент', 'элемента', 'элементов') + ' · Enter — открыть, долгое нажатие — действия');
          return;
        }
        lastSignature = signature;
        renderList();
      });
    }

    function stopTimer() {
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
    }

    function startTimer() {
      stopTimer();
      load();
      timer = setInterval(load, 15000);
    }

    this.create = function () {
      injectDownloadsStyle();
      try { scroll.minus(top[0]); } catch (e) {}
      this.activity.loader(false);
      this.activity.toggle();
      try { Lampa.Layer.update(); } catch (e) {}
      return this.render();
    };

    this.resize = function () {
      try { scroll.minus(top[0]); } catch (e) {}
      try { Lampa.Layer.update(); } catch (e) {}
    };

    this.render = function () {
      return html;
    };

    this.start = function () {
      Lampa.Controller.add('content', {
        link: this,
        toggle: function () {
          try { Lampa.Controller.collectionSet(scroll.render()); } catch (e) {}
          try { Lampa.Controller.collectionFocus(last || false, scroll.render()); } catch (e) {}
        },
        left: function () {
          var items = list.find('.media-poster');
          var index = last ? items.index(last) : -1;
          if (index < 0 || index % libraryColumns() === 0) Lampa.Controller.toggle('menu');
          else moveFocus(-1);
        },
        right: function () {
          moveFocus(1);
        },
        up: function () {
          var items = list.find('.media-poster');
          var index = last ? items.index(last) : -1;
          if (index < 0 || index - libraryColumns() < 0) Lampa.Controller.toggle('head');
          else moveColumn(-1);
        },
        down: function () {
          moveColumn(1);
        },
        back: function () {
          Lampa.Activity.backward();
        }
      });
      Lampa.Controller.toggle('content');
      try { scroll.minus(top[0]); } catch (e) {}
      try { Lampa.Layer.update(); } catch (e) {}
      libraryReload = load;
      startTimer();
    };

    this.pause = function () {
      stopTimer();
    };

    this.stop = function () {
      stopTimer();
    };

    this.destroy = function () {
      stopTimer();
      if (libraryReload === load) libraryReload = null;
      try { scroll.destroy(); } catch (e) {}
      html.remove();
    };
  }

  function libraryEscape(text) {
    return String(text == null ? '' : text)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function libraryHash(text) {
    var hash = 5381;
    text = String(text || '');
    for (var i = 0; i < text.length; i++) {
      hash = ((hash << 5) + hash + text.charCodeAt(i)) | 0;
    }
    return (hash >>> 0).toString(36);
  }

  function libraryLocalCard(kind, item) {
    item = item || {};
    var isSeries = kind === 'series';
    var title = String(item.title || item.name || '').trim();
    if (!title) title = 'Без названия';
    var year = String(item.year || '').trim();
    var rawPath = String(item.rel || item.title_rel || item.name || '');
    var tmdbid = String(item.tmdbid || (rawPath.match(/\[tmdbid-(\d+)\]/i) || [])[1] || '').trim();
    var imdbid = String(item.imdbid || (rawPath.match(/\[imdbid-(tt\d+)\]/i) || [])[1] || '').trim();
    var lines = ['Локальная медиатека'];
    if (item.videos) {
      lines.push('Файлов: ' + item.videos);
    }
    if (item.size) {
      lines.push('Размер: ' + mediaBytes(item.size));
    }
    if (item.rel) {
      lines.push('Путь: ' + item.rel);
    }
    var card = {
      id: 'local-' + kind + '-' + libraryHash(kind + ':' + (item.rel || item.name || title)),
      source: LOCAL_FULL_SOURCE,
      media_type: isSeries ? 'tv' : 'movie',
      title: title,
      original_title: item.original_title || title,
      tagline: 'Локальная медиатека',
      overview: lines.map(libraryEscape).join('<br>'),
      genres: [],
      production_companies: [],
      production_countries: [],
      keywords: { results: [] },
      runtime: 0,
      vote_average: 0,
      number_of_seasons: 0,
      number_of_episodes: 0,
      seasons: [],
      _local: {
        kind: kind,
        rel: item.rel || '',
        play_rel: item.play_rel || (item.kind === 'video' ? item.rel : ''),
        is_dir: Boolean(item.is_dir),
        name: item.name || title,
        title: title,
        year: year,
        tmdbid: tmdbid,
        imdbid: imdbid,
        season: item.season || 0,
        episode: item.episode || 0,
        number_of_seasons: Number(item.number_of_seasons) || 0,
        number_of_episodes: Number(item.number_of_episodes) || Number(item.videos) || 0,
        videos: item.videos || 0,
        size: item.size || 0,
        parent: item.parent || '',
        subtitles: item.subtitles || []
      }
    };
    if (isSeries) {
      card.name = title;
      card.original_name = item.original_name || card.original_title || title;
      card.number_of_seasons = Number(item.number_of_seasons) || 1;
      card.number_of_episodes = Number(item.number_of_episodes) || Number(item.videos) || 0;
      if (year) card.first_air_date = year + '-01-01';
    } else if (year) {
      card.release_date = year + '-01-01';
    }
    return card;
  }

  // Build the normal TMDB card for a library item.  Local files should never
  // open a second, local-only page: when the item has a TMDB identity the
  // canonical card is used and local playback becomes just one source button.
  function libraryCanonicalCard(kind, item, local) {
    item = item || {};
    local = local || item._local || {};
    var isSeries = kind === 'series';
    var tmdbid = String(item.tmdbid || local.tmdbid || '')
      .replace(/\D/g, '');
    if (!tmdbid) return null;
    var title = String(item.title || item.name || local.title || '').trim();
    if (!title) title = 'Без названия';
    var year = String(item.year || local.year || '').trim();
    var card = {
      id: tmdbid,
      source: 'tmdb',
      media_type: isSeries ? 'tv' : 'movie',
      title: title,
      original_title: item.original_title || local.original_title || title,
      tagline: '',
      overview: item.overview || local.overview || '',
      genres: [],
      production_companies: [],
      production_countries: [],
      keywords: { results: [] },
      runtime: 0,
      vote_average: 0,
      number_of_seasons: 0,
      number_of_episodes: 0,
      seasons: []
    };
    if (isSeries) {
      card.name = title;
      card.original_name = item.original_name || card.original_title;
      card.number_of_seasons = Number(local.number_of_seasons) || 1;
      card.number_of_episodes = Number(local.number_of_episodes) ||
        Number(local.videos) || 0;
      if (year) card.first_air_date = year + '-01-01';
    } else if (year) {
      card.release_date = year + '-01-01';
    }
    try {
      libraryPosterStoreLoad();
      var cached = libraryPosterCache[
        libraryPosterKey(kind, { tmdbid: tmdbid, title: title, year: year })
      ];
      if (cached) {
        if (cached.poster) {
          card.poster = cached.poster;
          card.img = cached.poster;
        }
        if (!card.overview && cached.overview) card.overview = cached.overview;
        if (!card.original_title && cached.original_title) {
          card.original_title = cached.original_title;
          if (isSeries) card.original_name = cached.original_title;
        }
      }
    } catch (e) {}
    return card;
  }

  // Card used when the user starts local playback directly from the library
  // list.  Passing the canonical card to Lampa's player keeps a single history
  // entry instead of adding a parallel "local-" one.
  function libraryPlayCard(kind, item) {
    var localCard = libraryLocalCard(kind, item);
    var canonical = libraryCanonicalCard(kind, item, localCard._local);
    if (!canonical) return localCard;
    canonical._local = localCard._local;
    return canonical;
  }

  // ------------------------------------------------------------------
  // local watch history
  //
  // Lampa's "Продолжить просмотр" row reads Favorite history.  A local card
  // stores only whitelisted fields there, so keep the real _local payload in
  // our own small map and rehydrate it when the card is opened again.
  // ------------------------------------------------------------------

  var LOCAL_HISTORY_KEY = 'media_dl_local_history_v1';
  var localHistoryCards = {};
  var localHistoryLoaded = false;

  // Last episode played from the canonical card.  It keeps "continue" working
  // without adding a second, local-only item to Lampa's history row.
  var LOCAL_RESUME_KEY = 'media_dl_local_resume_v1';
  var localResumeCards = {};
  var localResumeLoaded = false;

  function localResumeStoreLoad() {
    if (localResumeLoaded) return;
    localResumeLoaded = true;
    try {
      var raw = localStorage.getItem(LOCAL_RESUME_KEY);
      var parsed = raw ? JSON.parse(raw) : null;
      if (parsed && typeof parsed === 'object') localResumeCards = parsed;
    } catch (e) {}
  }

  function localResumeStoreSave() {
    try {
      localStorage.setItem(LOCAL_RESUME_KEY, JSON.stringify(localResumeCards));
    } catch (e) {}
  }

  function localResumeKey(kind, id) {
    return String(kind || 'movies') + ':' + String(id || '');
  }

  function localResumeRemember(kind, id, entry) {
    id = String(id || '').replace(/\D/g, '');
    if (!id) return;
    localResumeStoreLoad();
    var previous = localResumeCards[localResumeKey(kind, id)] || {};
    var data = {
      kind: kind,
      season: Number(entry && entry.season) || previous.season || 0,
      episode: Number(entry && entry.episode) || previous.episode || 0,
      rel: (entry && entry.rel) || previous.rel || '',
      play_rel: (entry && entry.play_rel) || previous.play_rel || '',
      series_rel: (entry && (entry.series_rel || entry.rel)) || previous.series_rel || '',
      title: (entry && entry.title) || previous.title || ''
    };
    localResumeCards[localResumeKey(kind, id)] = data;
    localResumeStoreSave();
  }

  function localResumeLookup(kind, id) {
    id = String(id || '').replace(/\D/g, '');
    if (!id) return null;
    localResumeStoreLoad();
    return localResumeCards[localResumeKey(kind, id)] || null;
  }

  function localResumeForget(kind, rel) {
    localResumeStoreLoad();
    var changed = false;
    Object.keys(localResumeCards).forEach(function (id) {
      var item = localResumeCards[id];
      if (!item) return;
      if (kind && item.kind !== kind) return;
      if (!localPathUnder(item.rel, rel) &&
          !localPathUnder(item.play_rel, rel) &&
          !localPathUnder(item.series_rel, rel)) return;
      delete localResumeCards[id];
      changed = true;
    });
    if (changed) localResumeStoreSave();
  }


  function localHistoryStoreLoad() {
    if (localHistoryLoaded) return;
    localHistoryLoaded = true;
    try {
      var raw = localStorage.getItem(LOCAL_HISTORY_KEY);
      var parsed = raw ? JSON.parse(raw) : null;
      if (parsed && typeof parsed === 'object') localHistoryCards = parsed;
    } catch (e) {}
    localHistoryMigrate();
  }

  // Older builds stored a separate "local-" item even when the movie had a
  // TMDB id.  Fold those into the canonical history entry once, so the
  // "continue" row stops showing the same title twice.
  function localHistoryMigrate() {
    var changed = false;
    Object.keys(localHistoryCards).forEach(function (id) {
      if (id.indexOf('local-') !== 0) return;
      var entry = localHistoryCards[id];
      if (!entry) return;
      var card = localHistoryCard(entry);
      if (String(card.source || '') !== 'tmdb' || !/^\d+$/.test(String(card.id || ''))) return;
      delete localHistoryCards[id];
      localHistoryCards[String(card.id)] = entry;
      changed = true;
      if (window.Lampa && Lampa.Favorite && Lampa.Favorite.remove) {
        try { Lampa.Favorite.remove('history', { id: id }); } catch (e) {}
      }
      if (window.Lampa && Lampa.Favorite && Lampa.Favorite.add) {
        try { Lampa.Favorite.add('history', card, 100); } catch (e) {}
      }
    });
    if (changed) localHistoryStoreSave();
  }

  // A canonical card is the normal TMDB/CUB card: a numeric id and no local
  // source marker.  Everything else is a local-only card.
  function localHistoryIsCanonical(card) {
    if (!card) return false;
    var id = String(card.id || '');
    var source = String(card.source || '');
    if (source === LOCAL_FULL_SOURCE || id.indexOf('local-') === 0) return false;
    return /^\d+$/.test(id);
  }

  function localHistoryTitleKey(kind, title, year) {
    var name = libraryTmdbNormalize(title || '');
    if (!name) return '';
    var value = String(year || '').replace(/\D/g, '').slice(0, 4);
    return (kind === 'series' ? 'series' : 'movies') + '|' + name + '|' + value;
  }

  function localHistoryLooseKey(kind, title) {
    var name = libraryTmdbNormalize(title || '');
    return name ? (kind === 'series' ? 'series' : 'movies') + '|' + name : '';
  }

  // Find the canonical history card that represents the same title.  The
  // exact key uses the year; the loose key is accepted only when it is unique,
  // so a remake or a same-name film is not merged by accident.
  function localHistoryFindCanonicalTwin(entry, cards) {
    var tmdbid = String(entry.tmdbid || '').replace(/\D/g, '');
    if (tmdbid) {
      for (var n = 0; n < cards.length; n++) {
        if (String(cards[n].id || '') === tmdbid) return cards[n];
      }
    }
    var key = localHistoryTitleKey(entry.kind, entry.title, entry.year);
    var loose = localHistoryLooseKey(entry.kind, entry.title);
    var originalLoose = localHistoryLooseKey(
      entry.kind, entry.original_title
    );
    var exact = null;
    var looseMatches = [];
    for (var i = 0; i < cards.length; i++) {
      var card = cards[i];
      if (!localHistoryIsCanonical(card)) continue;
      var names = [
        card.title || card.name,
        card.original_title || card.original_name
      ];
      var year = libraryTmdbItemYear(card);
      for (var n = 0; n < names.length; n++) {
        var name = names[n];
        if (!name) continue;
        if (key && localHistoryTitleKey(entry.kind, name, year) === key) {
          exact = card;
          break;
        }
        var looseName = localHistoryLooseKey(entry.kind, name);
        if ((loose && looseName === loose) ||
            (originalLoose && looseName === originalLoose)) {
          looseMatches.push(card);
          break;
        }
      }
      if (exact) break;
    }
    if (exact) return exact;
    // Several same-name canonical cards mean a remake or a duplicate source;
    // do not guess in that case.
    var unique = [];
    for (var m = 0; m < looseMatches.length; m++) {
      if (unique.indexOf(looseMatches[m]) < 0) unique.push(looseMatches[m]);
    }
    return unique.length === 1 ? unique[0] : null;
  }

  // Remove a local-only history card and replace it with the canonical card.
  // The local payload stays in our own map, so "continue" still knows which
  // file and episode to resume.
  var localHistoryMutating = 0;

  function localHistoryMergeCard(localCard, canonicalCard, entry, where) {
    if (!canonicalCard) return false;
    where = where || 'history';
    var oldId = String(localCard && localCard.id || '');
    var newId = String(canonicalCard.id || '');
    if (!newId) return false;
    entry = localHistoryCompact(entry);
    if (oldId && oldId !== newId) {
      // Only the history payload belongs to this category.  A bookmark/like
      // merge must not drop the local resume data that history still uses.
      if (where === 'history') delete localHistoryCards[oldId];
      if (window.Lampa && Lampa.Favorite && Lampa.Favorite.remove) {
        localHistoryMutating++;
        try { Lampa.Favorite.remove(where, { id: oldId }); } catch (e) {
        } finally { localHistoryMutating--; }
      }
    }
    if (where === 'history' && (entry.rel || entry.play_rel)) {
      localHistoryCards[newId] = entry;
      localHistoryStoreSave();
      if (entry.kind === 'series') {
        localResumeRemember(entry.kind, newId, entry);
      }
    }
    if (window.Lampa && Lampa.Favorite && Lampa.Favorite.add) {
      localHistoryMutating++;
      try { Lampa.Favorite.add(where, canonicalCard, 100); } catch (e) {
      } finally { localHistoryMutating--; }
    }
    return true;
  }

  function localFavoriteEntryFromCard(card) {
    card = card || {};
    var id = String(card.id || '');
    var local = card._local || localHistoryCards[id] || null;
    var kind = (card.media_type === 'tv' || card.media_type === 'series' || card.name)
      ? 'series' : 'movies';
    if (local && local.kind) kind = local.kind;
    return localHistoryCompact(local || {
      kind: kind,
      rel: '',
      play_rel: '',
      title: card.title || card.name || '',
      year: libraryTmdbItemYear(card),
      tmdbid: /^\d+$/.test(id) ? id : ''
    });
  }

  // A local-only card can be bookmarked, liked or marked as watched before
  // its TMDB identity is known.  Fold those cards into the canonical card in
  // every list, not just "Continue watching", so the same title never shows
  // up twice because one copy came from the local library.
  function localFavoritesDedupe(canonicalCards) {
    if (!window.Lampa || !Lampa.Favorite || !Lampa.Favorite.get) return;
    var categories = ['book', 'like', 'wath'];
    for (var c = 0; c < categories.length; c++) {
      var where = categories[c];
      var cards = [];
      try { cards = Lampa.Favorite.get({ type: where }) || []; } catch (e) { continue; }
      if (!cards.length) continue;
      var canonical = (canonicalCards || []).slice();
      // A bookmark or like may exist without a matching history row (for
      // example after the user cleared history), so include this list's own
      // canonical cards in the twin search as well.
      for (var n = 0; n < cards.length; n++) {
        if (localHistoryIsCanonical(cards[n])) canonical.push(cards[n]);
      }
      for (var i = 0; i < cards.length; i++) {
        var card = cards[i];
        if (localHistoryIsCanonical(card)) continue;
        var id = String(card.id || '');
        var local = card._local || localHistoryCards[id] || null;
        if (!local && id.indexOf('local-') !== 0 &&
            String(card.source || '') !== LOCAL_FULL_SOURCE) {
          continue;
        }
        var entry = localFavoriteEntryFromCard(card);
        var twin = localHistoryFindCanonicalTwin(entry, canonical);
        if (twin) localHistoryMergeCard(card, twin, entry, where);
      }
    }
  }

  // Cleanup runs after playback and after Lampa reloads its bookmarks, not
  // once per session: a local card created ten minutes after startup used to
  // stay duplicated until the next full reload.
  var localHistoryCleanupRunning = false;
  var localHistoryCleanupAgain = false;
  var localHistoryCleanupTimer = null;
  var localHistoryResolveCache = {};

  function scheduleLocalHistoryCleanup(delay) {
    clearTimeout(localHistoryCleanupTimer);
    localHistoryCleanupTimer = setTimeout(localHistoryCleanup, delay || 1200);
  }

  // The same title can enter history twice from two metadata sources with two
  // numeric ids (for example a TMDB card and a provider card).  Both look
  // canonical, so the local-card cleanup never touched them.  Keep one card
  // per title/year, preferring the TMDB card.
  function localHistoryDedupeCanonical(cards) {
    var seen = {};
    var dropped = [];
    var kept = [];
    for (var i = 0; i < cards.length; i++) {
      var card = cards[i];
      if (!localHistoryIsCanonical(card)) {
        kept.push(card);
        continue;
      }
      var kind = (card.media_type === 'tv' || card.media_type === 'series' ||
        card.name) ? 'series' : 'movies';
      var year = String(libraryTmdbItemYear(card) || '').slice(0, 4);
      var names = [
        card.title || card.name,
        card.original_title || card.original_name
      ];
      var keys = [];
      for (var n = 0; n < names.length; n++) {
        var name = libraryTmdbNormalize(names[n] || '');
        if (name && year) keys.push(kind + '|' + year + '|' + name);
      }
      if (!keys.length) {
        kept.push(card);
        continue;
      }
      var previous = null;
      for (var k = 0; k < keys.length; k++) {
        if (seen[keys[k]]) {
          previous = seen[keys[k]];
          break;
        }
      }
      if (previous) {
        var preferNew = String(card.source || '') === 'tmdb' &&
          String(previous.source || '') !== 'tmdb';
        var keep = preferNew ? card : previous;
        var drop = preferNew ? previous : card;
        var index = kept.indexOf(previous);
        if (index >= 0) kept.splice(index, 1);
        if (keep === card) kept.push(card);
        else if (kept.indexOf(keep) < 0) kept.push(keep);
        for (var d = 0; d < keys.length; d++) seen[keys[d]] = keep;
        dropped.push(drop);
        continue;
      }
      for (var s = 0; s < keys.length; s++) seen[keys[s]] = card;
      kept.push(card);
    }
    for (var r = 0; r < dropped.length; r++) {
      var id = String(dropped[r].id || '');
      if (!id) continue;
      if (window.Lampa && Lampa.Favorite && Lampa.Favorite.remove) {
        localHistoryMutating++;
        try { Lampa.Favorite.remove('history', { id: id }); } catch (e) {
        } finally { localHistoryMutating--; }
      }
    }
    return kept;
  }

  function localHistoryCleanup() {
    if (!window.Lampa || !Lampa.Favorite || !Lampa.Favorite.get) return;
    if (localHistoryCleanupRunning) {
      localHistoryCleanupAgain = true;
      return;
    }
    localHistoryCleanupRunning = true;
    localHistoryCleanupAgain = false;
    localHistoryStoreLoad();
    var cards = [];
    try {
      cards = Lampa.Favorite.get({ type: 'history' }) || [];
    } catch (e) {
      localHistoryCleanupRunning = false;
      return;
    }
    var canonical = [];
    cards = localHistoryDedupeCanonical(cards);
    for (var i = 0; i < cards.length; i++) {
      if (localHistoryIsCanonical(cards[i])) canonical.push(cards[i]);
    }
    var pending = [];
    cards.forEach(function (card) {
      if (localHistoryIsCanonical(card)) return;
      var id = String(card.id || '');
      var local = card._local || localHistoryCards[id] || null;
      if (!local && id.indexOf('local-') !== 0 &&
          String(card.source || '') !== LOCAL_FULL_SOURCE) {
        return;
      }
      var entry = localFavoriteEntryFromCard(card);
      var twin = localHistoryFindCanonicalTwin(entry, canonical);
      if (twin) {
        localHistoryMergeCard(card, twin, entry, 'history');
        return;
      }
      pending.push({ card: card, entry: entry });
    });
    localFavoritesDedupe(canonical);

    var batch = pending.slice(0, 40);
    var index = 0;
    function finish() {
      localHistoryCleanupRunning = false;
      if (localHistoryCleanupAgain) {
        localHistoryCleanupAgain = false;
        scheduleLocalHistoryCleanup(1500);
      }
    }
    function resolveItem(item) {
      var key = localHistoryTitleKey(
        item.entry.kind, item.entry.title, item.entry.year
      ) + '|' + String(item.entry.tmdbid || '');
      if (Object.prototype.hasOwnProperty.call(localHistoryResolveCache, key)) {
        var cachedId = localHistoryResolveCache[key];
        if (cachedId) {
          var cachedCard = libraryCanonicalCard(item.entry.kind, {
            tmdbid: cachedId,
            title: item.entry.title,
            original_title: item.entry.original_title,
            year: item.entry.year,
            overview: item.entry.overview
          }, item.entry);
          if (cachedCard) {
            localHistoryMergeCard(item.card, cachedCard, item.entry, 'history');
            return true;
          }
        }
        return false;
      }
      libraryTmdbResolve(item.entry, function (method, id) {
        localHistoryResolveCache[key] = id || '';
        if (id) {
          var canonicalCard = libraryCanonicalCard(item.entry.kind, {
            tmdbid: id,
            title: item.entry.title,
            original_title: item.entry.original_title,
            year: item.entry.year,
            overview: item.entry.overview
          }, item.entry);
          if (canonicalCard) {
            localHistoryMergeCard(item.card, canonicalCard, item.entry, 'history');
          }
        }
        next();
      });
      return null;
    }
    function next() {
      if (index >= batch.length) {
        // More local cards than one batch: let the next pass handle the
        // tail instead of leaving duplicates until a full reload.
        if (pending.length > batch.length) localHistoryCleanupAgain = true;
        finish();
        return;
      }
      var item = batch[index++];
      var result = resolveItem(item);
      if (result === null) return; // async callback calls next()
      setTimeout(next, 50);
    }
    next();
  }

  // Return the canonical version of a card used for local playback.  The
  // player itself writes history, so handing it a canonical card prevents a
  // parallel "local-" entry from being created in the first place.
  function localCanonicalCard(card) {
    if (!card) return null;
    if (localHistoryIsCanonical(card)) return card;
    var local = card._local || localHistoryCards[String(card.id || '')] || null;
    if (!local) return null;
    var tmdbid = String(local.tmdbid || '').replace(/\D/g, '');
    if (!tmdbid) {
      try {
        libraryPosterStoreLoad();
        var cached = libraryPosterCache[libraryPosterKey(local.kind, local)];
        if (cached && cached.id) tmdbid = String(cached.id).replace(/\D/g, '');
      } catch (e) {}
    }
    if (!tmdbid) return null;
    var canonical = libraryCanonicalCard(local.kind, {
      tmdbid: tmdbid,
      title: local.title || card.title || card.name || '',
      original_title: local.original_title || card.original_title || '',
      year: local.year || '',
      overview: local.overview || ''
    }, local);
    if (canonical) canonical._local = local;
    return canonical;
  }

  function localHistoryStoreSave() {
    try {
      localStorage.setItem(LOCAL_HISTORY_KEY, JSON.stringify(localHistoryCards));
    } catch (e) {}
  }

  function localHistoryCompact(local) {
    local = local || {};
    var kind = local.kind === 'series' ? 'series' : 'movies';
    return {
      kind: kind,
      rel: local.rel || local.play_rel || '',
      play_rel: local.play_rel || '',
      is_dir: Boolean(local.is_dir),
      name: local.name || local.title || '',
      title: local.title || local.name || '',
      original_title: local.original_title || local.original_name || '',
      year: String(local.year || '').trim(),
      tmdbid: String(local.tmdbid || '').replace(/\D/g, ''),
      imdbid: local.imdbid || '',
      poster_path: local.poster_path || '',
      backdrop_path: local.backdrop_path || '',
      overview: local.overview || '',
      season: kind === 'series' ? (Number(local.season) || 0) : 0,
      episode: kind === 'series' ? (Number(local.episode) || 0) : 0,
      number_of_seasons: Number(local.number_of_seasons) || 0,
      number_of_episodes: Number(local.number_of_episodes) || 0,
      videos: Number(local.videos) || 0,
      size: Number(local.size) || 0,
      parent: local.parent || '',
      subtitles: local.subtitles || []
    };
  }

  function localHistoryCard(entry) {
    entry = localHistoryCompact(entry);
    var cached = null;
    try {
      libraryPosterStoreLoad();
      cached = libraryPosterCache[libraryPosterKey(entry.kind, entry)];
    } catch (e) {}
    var tmdbid = String(entry.tmdbid || (cached && cached.id) || '')
      .replace(/\D/g, '');
    if (tmdbid) {
      var canonical = libraryCanonicalCard(entry.kind, {
        tmdbid: tmdbid,
        title: entry.title || (cached && cached.title) || '',
        original_title: entry.original_title || '',
        year: entry.year || (cached && cached.year) || '',
        overview: entry.overview || ''
      }, {
        tmdbid: tmdbid,
        title: entry.title || '',
        year: entry.year || '',
        overview: entry.overview || '',
        original_title: entry.original_title || ''
      });
      if (canonical) {
        if (cached) {
          if (cached.poster) {
            canonical.poster = cached.poster;
            canonical.img = cached.poster;
          }
          if (cached.title) {
            canonical.title = cached.title;
            if (canonical.media_type === 'tv') canonical.name = cached.title;
          }
          if (cached.original_title) {
            canonical.original_title = cached.original_title;
            if (canonical.media_type === 'tv') canonical.original_name = cached.original_title;
          }
          if (cached.overview) canonical.overview = cached.overview;
          if (cached.year) {
            entry.year = cached.year;
            if (canonical.media_type === 'tv') {
              canonical.first_air_date = cached.year + '-01-01';
            } else {
              canonical.release_date = cached.year + '-01-01';
            }
          }
        }
        if (entry.poster_path) canonical.poster_path = entry.poster_path;
        if (entry.backdrop_path) canonical.backdrop_path = entry.backdrop_path;
        if (entry.overview && !canonical.overview) canonical.overview = entry.overview;
        return canonical;
      }
    }
    var card = libraryLocalCard(entry.kind, entry);
    if (cached) {
      if (cached.poster) {
        card.poster = cached.poster;
        card.img = cached.poster;
      }
      if (cached.title) {
        card.title = cached.title;
        if (card.media_type === 'tv') card.name = cached.title;
      }
      if (cached.original_title) {
        card.original_title = cached.original_title;
        if (card.media_type === 'tv') card.original_name = cached.original_title;
      }
      if (cached.overview) card.overview = cached.overview;
      if (cached.year) entry.year = cached.year;
    }
    if (entry.poster_path) card.poster_path = entry.poster_path;
    if (entry.backdrop_path) card.backdrop_path = entry.backdrop_path;
    if (entry.overview) card.overview = entry.overview;
    if (card.media_type === 'tv') {
      card.number_of_seasons = card.number_of_seasons || 1;
      if (!card.first_air_date) card.first_air_date = '1970-01-01';
    }
    card._local = localHistoryCompact(entry);
    return card;
  }

  function localHistoryRemember(entry) {
    entry = localHistoryCompact(entry);
    if (!entry.rel) return;
    try {
      libraryPosterStoreLoad();
      var cached = libraryPosterCache[libraryPosterKey(entry.kind, entry)];
      if (cached) {
        entry.original_title = entry.original_title || cached.original_title || '';
        entry.title = entry.title || cached.title || '';
        entry.year = entry.year || cached.year || '';
        if (!entry.tmdbid && cached.id) entry.tmdbid = String(cached.id);
      }
    } catch (e) {}
    var card = localHistoryCard(entry);
    var canonical = String(card.source || '') === 'tmdb' &&
      /^\d+$/.test(String(card.id || ''));
    if (!canonical && window.Lampa && Lampa.Favorite && Lampa.Favorite.get) {
      // Lampa's torrent/online flow may already have written the canonical
      // card before our Player start hook runs.  Adopt it instead of adding
      // a second, "local-" history card for the same title.
      var existing = [];
      try { existing = Lampa.Favorite.get({ type: 'history' }) || []; } catch (e) {}
      var twin = localHistoryFindCanonicalTwin(entry, existing);
      if (twin) {
        card = twin;
        canonical = true;
        entry.tmdbid = String(twin.id);
        if (!entry.title) entry.title = twin.title || twin.name || '';
        if (!entry.year) entry.year = libraryTmdbItemYear(twin);
      }
    }
    if (canonical) {
      // A previous build may have stored the same file under a "local-" id.
      // Drop that stale duplicate now that we know the canonical card.
      Object.keys(localHistoryCards).forEach(function (id) {
        if (id === String(card.id)) return;
        var old = localHistoryCards[id];
        if (!old) return;
        if (!old.rel && !old.play_rel) return;
        if (old.rel !== entry.rel && old.play_rel !== entry.play_rel &&
            !localPathUnder(old.rel, entry.rel) &&
            !localPathUnder(entry.rel, old.rel)) return;
        delete localHistoryCards[id];
        if (window.Lampa && Lampa.Favorite && Lampa.Favorite.remove) {
          try { Lampa.Favorite.remove('history', { id: id }); } catch (e) {}
        }
      });
    }
    localHistoryCards[card.id] = entry;
    localHistoryStoreSave();
    if (canonical) {
      // The canonical card keeps one history entry.  Only remember the
      // episode so the local source resumes in the right place.
      localResumeRemember(entry.kind, card.id, entry);
    }
    if (window.Lampa && Lampa.Favorite && Lampa.Favorite.add) {
      try { Lampa.Favorite.add('history', card, 100); } catch (e) {}
    }
    // Lampa writes its own history around the same 'start' event.  Dedupe
    // again after both writes so a local card cannot survive as a twin until
    // the next full reload.
    scheduleLocalHistoryCleanup(2500);
  }

  function localPathUnder(value, root) {
    value = String(value || '');
    root = String(root || '');
    if (!root) return false;
    return value === root || value.indexOf(root + '/') === 0;
  }

  function localHistoryForget(kind, rel) {
    localHistoryStoreLoad();
    var removed = [];
    Object.keys(localHistoryCards).forEach(function (id) {
      var item = localHistoryCards[id];
      if (!item) return;
      if (kind && item.kind !== kind) return;
      if (!localPathUnder(item.rel, rel) && !localPathUnder(item.play_rel, rel)) return;
      delete localHistoryCards[id];
      removed.push(id);
    });
    if (!removed.length) return;
    localHistoryStoreSave();
    localResumeForget(kind, rel);
    if (window.Lampa && Lampa.Favorite && Lampa.Favorite.remove) {
      for (var i = 0; i < removed.length; i++) {
        try { Lampa.Favorite.remove('history', { id: removed[i] }); } catch (e) {}
      }
    }
  }

  function localHistoryRehydrate(card) {
    if (!card || card._local) return card;
    var id = String(card.id || '');
    if (String(card.source || '') !== LOCAL_FULL_SOURCE && id.indexOf('local-') !== 0) return card;
    localHistoryStoreLoad();
    var entry = localHistoryCards[id];
    if (!entry) return card;
    card._local = localHistoryCompact(entry);
    return card;
  }

  function rememberLocalHistoryFromPlay(data) {
    if (!data || !data._localKind) return;
    var kind = data._localKind === 'series' ? 'series' : 'movies';
    var card = data.card || null;
    var local = card && card._local ? localHistoryCompact(card._local) : {};
    var playRel = data._localRel || local.play_rel || '';
    var seriesRel = data._localSeriesRel || local.rel || playRel;
    local.kind = kind;
    local.rel = kind === 'series' ? (seriesRel || playRel) : playRel;
    local.play_rel = playRel;
    local.season = kind === 'series' ? (Number(data.season) || local.season || 0) : 0;
    local.episode = kind === 'series' ? (Number(data.episode) || local.episode || 0) : 0;
    if (!local.title) local.title = (card && (card.title || card.name)) || data.title || '';
    if (!local.name) local.name = local.title;
    if (!local.year) {
      local.year = String((card && (card.release_date || card.first_air_date)) || '').slice(0, 4);
    }
    if (!local.tmdbid && card && /^\d+$/.test(String(card.id || ''))) {
      local.tmdbid = String(card.id);
    }
    if (!local.original_title && card) {
      local.original_title = card.original_title || card.original_name || '';
    }
    if (!local.poster_path && card) local.poster_path = card.poster_path || '';
    if (!local.backdrop_path && card) local.backdrop_path = card.backdrop_path || '';
    if (!local.overview && card) local.overview = card.overview || '';
    if (card && /^\d+$/.test(String(card.id || ''))) {
      // Local playback from a normal TMDB card: keep the canonical identity
      // so history has one entry, not a parallel "local-" one.
      local.tmdbid = local.tmdbid || String(card.id);
    }
    localHistoryRemember(local);
  }

  function installLocalHistory() {
    if (!window.Lampa || !Lampa.Player || !Lampa.Player.listener) return;
    if (Lampa.Player.listener.__mediaLocalHistory) return;
    Lampa.Player.listener.__mediaLocalHistory = true;
    Lampa.Player.listener.follow('start', rememberLocalHistoryFromPlay);
    localHistoryStoreLoad();
    // A local card can be bookmarked or liked after playback starts.  Those
    // actions create another local copy in a different list, so react to
    // Lampa's own favorite events instead of waiting for the next reload.
    if (Lampa.Listener && Lampa.Listener.follow && !Lampa.Listener.__mediaLocalHistoryEvents) {
      Lampa.Listener.__mediaLocalHistoryEvents = true;
      Lampa.Listener.follow('state:changed', function (event) {
        if (localHistoryMutating > 0) return;
        if (!event || event.target !== 'favorite') return;
        scheduleLocalHistoryCleanup(2500);
      });
    }
    // Lampa loads account bookmarks asynchronously.  Run the cleanup after
    // the first paint and again later, when a slow sync has filled history.
    setTimeout(localHistoryCleanup, 4000);
    setTimeout(localHistoryCleanup, 15000);
    setTimeout(localHistoryCleanup, 45000);
  }

  // ------------------------------------------------------------------
  // server-side watch progress
  //
  // Lampa's Timeline is per browser profile.  The local library is opened
  // from a TV, a phone and the desktop app, so "continue" also needs a copy
  // on the server.  The player start hook below samples the real video
  // element, which keeps the time accurate for direct play, HLS copy mode
  // and software transcoding alike.
  // ------------------------------------------------------------------

  var localProgressContext = null;
  var localProgressTimer = null;

  function localProgressVideo() {
    try {
      var video = window.Lampa && Lampa.PlayerVideo && Lampa.PlayerVideo.video
        ? Lampa.PlayerVideo.video() : null;
      if (video && typeof video.currentTime === 'number') return video;
    } catch (e) {}
    try {
      if (window.__mediaPlayer && window.__mediaPlayer.video) {
        var embedded = window.__mediaPlayer.video();
        if (embedded && typeof embedded.currentTime === 'number') return embedded;
      }
    } catch (e) {}
    return null;
  }

  function localProgressSnapshot() {
    var video = localProgressVideo();
    var time = video ? (Number(video.currentTime) || 0) : 0;
    var duration = video ? (Number(video.duration) || 0) : 0;
    if (duration && !isFinite(duration)) duration = 0;
    return { time: time, duration: duration };
  }

  function localProgressSend(context, snapshot) {
    if (!context || !context.rel) return;
    var token = getToken();
    if (!token) return;
    var time = snapshot && snapshot.time;
    var duration = snapshot && snapshot.duration;
    if (!(time > 0.5)) return;
    api(
      '/library/progress',
      {
        type: context.kind,
        name: context.rel,
        series: context.series || '',
        season: context.season || 0,
        episode: context.episode || 0,
        time: time,
        duration: duration || context.duration || 0
      },
      token,
      function () {}
    );
    if (context.kind === 'series' && context.id) {
      localResumeRemember('series', context.id, {
        season: context.season,
        episode: context.episode,
        rel: context.series || context.rel,
        play_rel: context.rel,
        series_rel: context.series || context.rel,
        title: context.title || ''
      });
    }
  }

  function localProgressFlush() {
    if (localProgressContext) {
      localProgressSend(localProgressContext, localProgressSnapshot());
    }
  }

  function localProgressBindVideo() {
    var video = localProgressVideo();
    if (!video || video.__mediaProgressBound) return;
    video.__mediaProgressBound = true;
    try {
      video.addEventListener('pause', function () { localProgressFlush(); });
      video.addEventListener('ended', function () {
        if (!localProgressContext) return;
        var snapshot = localProgressSnapshot();
        if (snapshot.duration) snapshot.time = snapshot.duration;
        localProgressSend(localProgressContext, snapshot);
      });
    } catch (e) {}
  }

  function localProgressStart(data) {
    clearInterval(localProgressTimer);
    localProgressTimer = null;
    if (!data || !data._localKind || !data._localRel) {
      localProgressContext = null;
      return;
    }
    var card = data.card || null;
    var local = (card && card._local) || {};
    localProgressBegin({
      kind: data._localKind === 'series' ? 'series' : 'movies',
      rel: data._localRel,
      series: data._localSeriesRel || local.rel || '',
      season: Number(data.season) || 0,
      episode: Number(data.episode) || 0,
      duration: 0,
      id: card && /^\d+$/.test(String(card.id || '')) ? String(card.id) : '',
      title: (card && (card.title || card.name)) || data.title || ''
    });
  }

  function localProgressBegin(context) {
    clearInterval(localProgressTimer);
    localProgressTimer = null;
    localProgressContext = context || null;
    if (!localProgressContext) return;
    var snapshot = localProgressSnapshot();
    if (snapshot.duration) localProgressContext.duration = snapshot.duration;
    localProgressBindVideo();
    localProgressTimer = setInterval(function () {
      if (!localProgressContext) return;
      localProgressBindVideo();
      var current = localProgressSnapshot();
      if (current.duration) localProgressContext.duration = current.duration;
      localProgressSend(localProgressContext, current);
    }, 10000);
  }

  function localProgressStop() {
    clearInterval(localProgressTimer);
    localProgressTimer = null;
    localProgressFlush();
    localProgressContext = null;
  }

  function installLocalProgress() {
    if (!window.Lampa || !Lampa.Player || !Lampa.Player.listener) return;
    if (Lampa.Player.listener.__mediaLocalProgress) return;
    Lampa.Player.listener.__mediaLocalProgress = true;
    Lampa.Player.listener.follow('start', localProgressStart);
    Lampa.Player.listener.follow('destroy', localProgressStop);
    Lampa.Player.listener.follow('error', localProgressStop);
  }

  function localProgressGet(kind, rel, callback) {
    var token = getToken();
    if (!token) {
      callback(null);
      return;
    }
    getApi(
      '/library/progress?type=' + encodeURIComponent(kind) +
        '&name=' + encodeURIComponent(rel),
      token,
      function (err, data) {
        callback(!err && data ? (data.progress || null) : null);
      },
      12000
    );
  }


  function libraryLocalData(card) {
    var recomend = [];
    try {
      var pool = librarySectionsCache[card._local.kind] || [];
      for (var i = 0; i < pool.length && recomend.length < 10; i++) {
        var candidate = pool[i];
        if (!candidate || candidate.rel === card._local.rel) continue;
        recomend.push(libraryLocalCard(card._local.kind, candidate));
      }
    } catch (e) {}
    return {
      movie: card,
      persons: { cast: [], crew: [] },
      // No online comments: an empty discuss object would add a blank
      // "Комментарии" row, so leave it out entirely.
      discuss: null,
      recomend: { results: recomend },
      simular: { results: [] },
      videos: { results: [] },
      reactions: { result: [] },
      metadata: {},
      episodes: null
    };
  }

  function libraryTmdbNormalize(text) {
    return String(text || '')
      .toLowerCase()
      .replace(/ё/g, 'е')
      .replace(/[^0-9a-zа-я]+/gi, ' ')
      .replace(/\s+/g, ' ')
      .trim();
  }

  function libraryTmdbItemYear(item) {
    var value = String((item && (item.release_date || item.first_air_date)) || '');
    var match = value.match(/((?:19|20)\d{2})/);
    return match ? match[1] : '';
  }

  function libraryTmdbPick(results, title, year, isSeries) {
    var wanted = libraryTmdbNormalize(title);
    var best = null;
    var bestScore = -999;
    results = results || [];
    for (var i = 0; i < results.length; i++) {
      var item = results[i] || {};
      var names = [item.title, item.name, item.original_title, item.original_name];
      var score = 0;
      for (var j = 0; j < names.length; j++) {
        var candidate = libraryTmdbNormalize(names[j]);
        if (!candidate || !wanted) continue;
        if (candidate === wanted) score = Math.max(score, 5);
        else if (candidate.indexOf(wanted) >= 0 || wanted.indexOf(candidate) >= 0) score = Math.max(score, 3);
      }
      var itemYear = libraryTmdbItemYear(item);
      if (year && itemYear) {
        if (itemYear === year) score += 2;
        else if (Math.abs(parseInt(itemYear, 10) - parseInt(year, 10)) <= 1) score += 1;
        else score -= 3;
      }
      if (score > bestScore) {
        bestScore = score;
        best = item;
      }
    }
    return bestScore >= 2 ? best : null;
  }

  function libraryTmdbSearch(local, callback) {
    var isSeries = local.kind === 'series';
    var method = isSeries ? 'tv' : 'movie';
    var title = String(local.title || '').trim();
    var year = String(local.year || '').replace(/\D/g, '').slice(0, 4);
    if (!title || !Lampa.Api.sources.tmdb.get) {
      callback(null, null);
      return;
    }
    function attempt(withYear) {
      var params = { query: title, page: 1 };
      if (withYear && year) {
        params.filter = {};
        params.filter[isSeries ? 'first_air_date_year' : 'year'] = year;
      }
      Lampa.Api.sources.tmdb.get(
        'search/' + method,
        params,
        function (json) {
          var picked = libraryTmdbPick((json && json.results) || [], title, year, isSeries);
          if (picked && picked.id) {
            callback(method, String(picked.id));
            return;
          }
          if (withYear) attempt(false);
          else callback(null, null);
        },
        function () {
          if (withYear) attempt(false);
          else callback(null, null);
        }
      );
    }
    attempt(true);
  }

  function libraryTmdbResolve(local, callback) {
    var isSeries = local.kind === 'series';
    var method = isSeries ? 'tv' : 'movie';
    var tmdb = String(local.tmdbid || '').replace(/\D/g, '');
    if (tmdb) {
      callback(method, tmdb);
      return;
    }
    var imdb = String(local.imdbid || '').replace(/[^A-Za-z0-9]/g, '');
    if (imdb && Lampa.Api.sources.tmdb.get) {
      Lampa.Api.sources.tmdb.get(
        'find/' + imdb + '?external_source=imdb_id',
        {},
        function (json) {
          var list = (json && (isSeries ? json.tv_results : json.movie_results)) || [];
          if (list.length && list[0] && list[0].id) {
            callback(method, String(list[0].id));
            return;
          }
          libraryTmdbSearch(local, callback);
        },
        function () { libraryTmdbSearch(local, callback); }
      );
      return;
    }
    libraryTmdbSearch(local, callback);
  }

  // ------------------------------------------------------------------
  // poster grid: resolve TMDB posters and localized titles in the
  // background, keep them in localStorage so the grid opens instantly.
  // ------------------------------------------------------------------
  var libraryPosterCache = {};
  var libraryPosterQueue = [];
  var libraryPosterActive = 0;
  var libraryPosterLoaded = false;

  function libraryInitials(text) {
    var words = String(text || '?')
      .replace(/[^0-9A-Za-zА-Яа-яЁё ]+/g, ' ')
      .trim()
      .split(/\s+/);
    var out = '';
    for (var i = 0; i < words.length && out.length < 2; i++) {
      if (words[i]) out += words[i].charAt(0).toUpperCase();
    }
    return out || '?';
  }

  function libraryPosterStoreLoad() {
    if (libraryPosterLoaded) return;
    libraryPosterLoaded = true;
    try {
      var raw = localStorage.getItem('media_dl_posters_v1');
      var parsed = raw ? JSON.parse(raw) : null;
      if (parsed && typeof parsed === 'object') libraryPosterCache = parsed;
    } catch (e) {}
  }

  function libraryPosterStoreSave() {
    try {
      var keys = Object.keys(libraryPosterCache);
      if (keys.length > 600) {
        for (var i = 0; i < keys.length - 600; i++) delete libraryPosterCache[keys[i]];
      }
      localStorage.setItem('media_dl_posters_v1', JSON.stringify(libraryPosterCache));
    } catch (e) {}
  }

  function libraryPosterKey(kind, item) {
    return kind + '|' + (item.tmdbid || '') + '|' +
      (item.title || item.name || '') + '|' + (item.year || '');
  }

  function libraryPosterPump() {
    while (libraryPosterActive < 3 && libraryPosterQueue.length) {
      var task = libraryPosterQueue.shift();
      libraryPosterActive++;
      task(function () {
        libraryPosterActive--;
        libraryPosterPump();
      });
    }
  }

  function libraryPosterResolve(kind, item, callback) {
    libraryPosterStoreLoad();
    var key = libraryPosterKey(kind, item);
    if (Object.prototype.hasOwnProperty.call(libraryPosterCache, key)) {
      callback(libraryPosterCache[key]);
      return;
    }
    libraryPosterQueue.push(function (done) {
      libraryTmdbResolve({
        kind: kind,
        title: item.title || item.name || '',
        year: item.year || '',
        tmdbid: item.tmdbid || '',
        imdbid: item.imdbid || ''
      }, function (method, id) {
        if (!id || !Lampa.Api.sources.tmdb.get) {
          libraryPosterCache[key] = null;
          libraryPosterStoreSave();
          done();
          callback(null);
          return;
        }
        Lampa.Api.sources.tmdb.get(method + '/' + id, {}, function (json) {
          json = json || {};
          var data = {
            id: String(id),
            poster: json.poster_path ? Lampa.Api.img(json.poster_path, 'w300') : '',
            title: json.title || json.name || '',
            original_title: json.original_title || json.original_name || '',
            year: String(json.release_date || json.first_air_date || '').slice(0, 4),
            overview: json.overview || ''
          };
          libraryPosterCache[key] = data;
          libraryPosterStoreSave();
          done();
          callback(data);
        }, function () {
          libraryPosterCache[key] = null;
          libraryPosterStoreSave();
          done();
          callback(null);
        });
      });
    });
    libraryPosterPump();
  }

  function libraryPosterApply(kind, item, img, titleEl, subEl) {
    var extra = subEl.attr('data-extra') || '';
    libraryPosterResolve(kind, item, function (data) {
      if (!data) return;
      if (data.poster) {
        img.attr('src', data.poster);
        img.one('load', function () { img.addClass('loaded'); });
        if (img[0] && img[0].complete && img[0].naturalWidth) img.addClass('loaded');
      }
      if (data.title) titleEl.text(data.title);
      var year = data.year || item.year || '';
      subEl.text([year, extra].filter(Boolean).join(' · '));
    });
  }

  function libraryTmdbReviews(json) {
    var list = (json && json.results) || [];
    var out = [];
    for (var i = 0; i < list.length; i++) {
      var review = list[i] || {};
      var text = String(review.content || '')
        .replace(/<[^>]*>/g, ' ')
        .replace(/&(?:#\d+|#x[0-9a-f]+|[a-z]+);/gi, ' ')
        .replace(/\s+/g, ' ')
        .trim();
      if (!text) continue;
      out.push({
        id: 'tmdb-review-' + (review.id || i),
        email: String(review.author || 'TMDB'),
        comment: text,
        text: text,
        liked: 0,
        params: {}
      });
    }
    return out;
  }

  function registerLocalFullSource() {
    if (!window.Lampa || !Lampa.Api || !Lampa.Api.sources) return false;
    if (Lampa.Api.sources[LOCAL_FULL_SOURCE]) return true;
    try {
      Lampa.Api.sources[LOCAL_FULL_SOURCE] = {
        full: function (params, oncomplete, onerror) {
          var card = localHistoryRehydrate(params && params.card);
          if (!card || !card._local) {
            if (onerror) onerror();
            return;
          }
          var local = card._local;
          var finished = false;
          var online = null;
          var onlineReady = false;
          var cubDiscuss = null;
          var cubReady = false;
          var tmdbReviewItems = [];
          var reviewsReady = false;
          var discussReady = false;
          var discussTimer = null;
          var fallbackTimer = null;
          var localData = null;
          var localReady = false;

          function finish(data) {
            if (finished) return;
            finished = true;
            if (discussTimer) clearTimeout(discussTimer);
            if (fallbackTimer) clearTimeout(fallbackTimer);
            var out = data || libraryLocalData(card);
            // Merge the real files into the TMDB card so the native episodes
            // screen and the episode row show the same season/episode layout
            // as a torrent does.
            try {
              if (out && out.movie && localData && localData.seasons) {
                applyLocalFull(out, out.movie, localData);
              }
            } catch (e) {}
            if (oncomplete) oncomplete(out);
          }

          function collectDiscuss() {
            var items = [];
            var seen = {};
            function add(list) {
              list = list || [];
              for (var i = 0; i < list.length; i++) {
                var item = list[i];
                if (!item) continue;
                var key = String(item.id || (String(item.email || '') + ':' + String(item.comment || item.text || '')));
                key = key.slice(0, 200);
                if (seen[key]) continue;
                seen[key] = true;
                items.push(item);
              }
            }
            if (online && online.discuss && online.discuss.result) add(online.discuss.result);
            if (cubDiscuss && cubDiscuss.result) add(cubDiscuss.result);
            add(tmdbReviewItems);
            return items.slice(0, 20);
          }

          function applyDiscuss(data) {
            if (!data) return;
            var items = collectDiscuss();
            if (items.length) {
              data.discuss = data.discuss || { page: 1 };
              data.discuss.result = items;
              data.discuss.page = data.discuss.page || 1;
            } else if (data.discuss) {
              delete data.discuss;
            }
          }

          function maybeFinish() {
            if (finished || !onlineReady || !localReady) return;
            if (online) applyDiscuss(online);
            finish(online || libraryLocalData(card));
          }

          function discussCheck() {
            if (cubReady && reviewsReady) {
              discussReady = true;
              if (discussTimer) clearTimeout(discussTimer);
              maybeFinish();
            }
          }

          function startDiscuss(method, id) {
            // Comments are useful but must never hold the card hostage.  Wait
            // at most four seconds, then render with whatever we have.
            discussTimer = setTimeout(function () {
              discussReady = true;
              maybeFinish();
            }, 4000);
            try {
              var cub = Lampa.Api.sources.cub;
              if (cub && cub.discussGet) {
                cub.discussGet(
                  { method: method, id: id, page: 1 },
                  function (json) {
                    cubDiscuss = json;
                    cubReady = true;
                    discussCheck();
                  },
                  function () {
                    cubReady = true;
                    discussCheck();
                  }
                );
              } else {
                cubReady = true;
              }
            } catch (e) {
              cubReady = true;
            }
            try {
              if (Lampa.Api.sources.tmdb.get) {
                Lampa.Api.sources.tmdb.get(
                  method + '/' + id + '/reviews',
                  { page: 1 },
                  function (json) {
                    tmdbReviewItems = libraryTmdbReviews(json);
                    reviewsReady = true;
                    discussCheck();
                  },
                  function () {
                    reviewsReady = true;
                    discussCheck();
                  }
                );
              } else {
                reviewsReady = true;
              }
            } catch (e) {
              reviewsReady = true;
            }
            discussCheck();
          }

          function startOnline(method, id) {
            if (!method || !id) {
              onlineReady = true;
              discussReady = true;
              maybeFinish();
              return;
            }
            if (!Lampa.Api.sources.tmdb || !Lampa.Api.sources.tmdb.full) {
              onlineReady = true;
              discussReady = true;
              maybeFinish();
              return;
            }
            local.tmdbid = String(id);
            startDiscuss(method, id);
            Lampa.Api.sources.tmdb.full(
              { method: method, id: id, source: 'tmdb', page: 1 },
              function (data) {
                online = data;
                onlineReady = true;
                if (online && online.movie) {
                  online.movie._local = local;
                  if (!online.movie.title && !online.movie.name) online.movie.title = local.title;
                  if (!online.movie.overview) online.movie.overview = card.overview;
                  if (!online.recomend || !online.recomend.results || !online.recomend.results.length) {
                    online.recomend = libraryLocalData(card).recomend;
                  }
                }
                maybeFinish();
              },
              function () {
                // No online card: do not wait for comments on a card that
                // will be rendered from local data anyway.
                onlineReady = true;
                discussReady = true;
                if (discussTimer) clearTimeout(discussTimer);
                maybeFinish();
              }
            );
          }

          // Local seasons are small and come from our own server; fetch them
          // before the card is rendered so Watch opens the real episode list.
          if (local.kind === 'series') {
            loadLocalSeasons(local.kind, local.rel, function (data) {
              localData = data || null;
              localReady = true;
              maybeFinish();
            });
          } else {
            localReady = true;
          }

          // A local card must always open, even when TMDB/CUB are slow or
          // unreachable.  Six seconds is a generous upper bound, but never
          // drop the local seasons to satisfy that bound.
          function fallbackFinish() {
            if (finished) return;
            if (!localReady) {
              fallbackTimer = setTimeout(fallbackFinish, 1000);
              return;
            }
            finish(libraryLocalData(card));
          }
          fallbackTimer = setTimeout(fallbackFinish, 6000);

          try {
            libraryTmdbResolve(local, startOnline);
          } catch (e) {
            localReady = true;
            finish(libraryLocalData(card));
          }
        },
        seasons: function (tv, from, oncomplete) {
          localSeasonsMerged(tv, from, oncomplete);
        }
      };
      return true;
    } catch (e) {
      return false;
    }
  }

  var localMatchCache = {};

  function localMatchCardKind(card) {
    var type = String(card.media_type || '').toLowerCase();
    if (type === 'tv' || type === 'series') return 'series';
    if (type === 'movie' || type === 'film') return 'movies';
    if (card.first_air_date || (card.name && !card.release_date)) return 'series';
    return 'movies';
  }

  // The auto-start logic below normally opens the torrent source menu as soon
  // as an online card is loaded.  When a local copy exists we want the card to
  // stay open so the user can choose between local playback and torrents.
  // These helpers let both parts wait for the local lookup result.
  function localMatchFinish(body, found) {
    body.data('localMatchBusy', false);
    body.data('localMatchDone', true);
    body.data('localMatchPending', false);
    body.data('localMatchFound', Boolean(found));
    var callbacks = body.data('localMatchCallbacks') || [];
    body.data('localMatchCallbacks', []);
    for (var i = 0; i < callbacks.length; i++) {
      try { callbacks[i](Boolean(found)); } catch (e) {}
    }
  }

  function localMatchWait(body, callback) {
    if (!body || !body.data('localMatchPending')) {
      callback(Boolean(body && body.data('localMatchFound')));
      return;
    }
    var callbacks = body.data('localMatchCallbacks') || [];
    callbacks.push(callback);
    body.data('localMatchCallbacks', callbacks);
    // Never block a card forever if the lookup hangs.
    setTimeout(function () {
      if (body.data('localMatchPending')) localMatchFinish(body, false);
    }, 5000);
  }

  // Any online movie or series card gets a "Смотреть локально" button when
  // the library already has a matching file.  The torrent and other source
  // buttons stay in place; local playback is just offered next to them.
  function maybeAddLocalMatch(card, body) {
    if (!card || card._local) return;
    if (body.data('localMatchBusy') || body.data('localMatchDone')) return;
    var token = getToken();
    if (!token) return;
    var kind = localMatchCardKind(card);
    var title = card.title || card.name || '';
    var original = card.original_title || card.original_name || '';
    var year = String(card.release_date || card.first_air_date || '').slice(0, 4);
    var tmdbid = card.id || '';
    var cacheKey = kind + '|' + tmdbid + '|' + title + '|' + year;
    body.data('localMatchBusy', true);
    body.data('localMatchPending', true);
    body.data('localMatchFound', false);

    function playMatch(match, context) {
      var fresh = getToken();
      if (!fresh) {
        ensureAuth(function () { playMatch(match, context); });
        return;
      }
      var matchKind = kind;
      var local = {
        kind: matchKind,
        rel: match.rel || '',
        play_rel: match.play_rel || '',
        is_dir: Boolean(match.is_dir),
        name: match.name || match.title || '',
        title: match.title || match.name || card.title || card.name || '',
        year: match.year || year,
        tmdbid: match.tmdbid || tmdbid,
        imdbid: match.imdbid || card.imdb_id || '',
        season: Number(match.season) || 0,
        episode: Number(match.episode) || 0,
        videos: match.videos || 0,
        size: match.size || 0,
        parent: match.parent || '',
        subtitles: match.subtitles || []
      };
      if (matchKind === 'series' && match.is_dir) {
        var resume = localResumeLookup(matchKind, card.id);
        if (resume) {
          if (resume.season) local.season = Number(resume.season) || 0;
          if (resume.episode) local.episode = Number(resume.episode) || 0;
          if (resume.series_rel || resume.rel) {
            local.rel = resume.series_rel || resume.rel;
          }
        }
      }
      if (!card._local) card._local = local;
      // playLocalCard understands the captured episode, a single-file
      // series and the native season list, so the source button behaves the
      // same as a local card's Watch button.
      playLocalCard(card, context || {});
    }

    function apply(match) {
      localMatchFinish(body, Boolean(match));
      if (!match) return;
      if (body.find('.button--local-source').length) return;
      // This is a real source entry, not a second action button: Lampa
      // collects .buttons--container children into the Watch source list.
      var button = $(
        '<div class="full-start__button selector button--local-source">' +
          '<svg><use xlink:href="#sprite-play"></use></svg>' +
          '<span>Локальный</span>' +
        '</div>'
      );
      button.on('hover:enter', function (context) {
        playMatch(match, context && typeof context === 'object' ? context : {});
      });
      var container = body.find('.buttons--container');
      if (container.length) container.append(button);
      else body.find('.full-start-new__buttons').append(button);
      // Make sure the Watch button stays available even when the source
      // buttons were grouped before this lookup finished.
      body.find('.full-start-new__buttons .button--play').removeClass('hide');
      toast('Найдена локальная копия: ' + (match.title || match.name || ''), 3500);
    }

    if (Object.prototype.hasOwnProperty.call(localMatchCache, cacheKey)) {
      apply(localMatchCache[cacheKey]);
      return;
    }
    getApi(
      '/library/find?type=' + encodeURIComponent(kind) +
        '&title=' + encodeURIComponent(title) +
        '&original_title=' + encodeURIComponent(original) +
        '&year=' + encodeURIComponent(year) +
        '&tmdbid=' + encodeURIComponent(tmdbid),
      token,
      function (err, data) {
        var match = (!err && data && data.match) || null;
        localMatchCache[cacheKey] = match;
        apply(match);
      }
    );
  }

  // A visible, per-series entry on the full card.  It sits next to Play and
  // Options, so it is reachable with a remote, a phone tap and a desktop
  // click, instead of hiding behind a long press in the library grid.
  function addFullAutoplayButton(card, body) {
    if (!body) return;
    body.find('.button--autoplay-settings').remove();
    if (autoplayKindOf(card) !== 'series') return;
    var button = $(
      '<div class="full-start__button selector button--autoplay-settings">' +
        '<svg viewBox="0 0 24 24" fill="none">' +
          '<use xlink:href="#sprite-edit"></use>' +
        '</svg>' +
        '<span>Автозапуск</span>' +
      '</div>'
    );
    button.on('hover:focus', cancelCardAutostart);
    button.on('hover:enter', function (event) {
      cancelCardAutostart();
      if (event && event.stopPropagation) event.stopPropagation();
      if (event && event.preventDefault) event.preventDefault();
      openTitleAutoplaySettings('series', card);
    });
    var options = body.find('.full-start-new__buttons .button--options');
    if (options.length) options.before(button);
    else body.find('.full-start-new__buttons').append(button);
  }

  // Downloading used to require opening a release and entering an episode.
  // The card itself now offers a release search: one movie, one season or the
  // whole series, using the saved voice-over/quality preferences.
  function addFullDownloadButton(card, body) {
    if (!body) return;
    body.find('.button--download-media').remove();
    if (!card || !(card.title || card.name)) return;
    // A local-only tile has no catalogue identity; searching its filename
    // would download an unrelated release.
    if (String(card.source || '') === LOCAL_FULL_SOURCE ||
        String(card.id || '').indexOf('local-') === 0) return;
    // Collections and other non-title cards share the full screen; do not
    // offer a release search for them.
    if (card.media_type !== 'movie' && card.media_type !== 'tv' &&
        !isSeries(card) && !card.release_date) return;
    var button = $(
      '<div class="full-start__button selector button--download-media">' +
        '<svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg">' +
          '<path d="M12 3v10m0 0 4-4m-4 4-4-4M5 17v1.5A2.5 2.5 0 0 0 7.5 21h9a2.5 2.5 0 0 0 2.5-2.5V17" ' +
          'stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>' +
        '</svg>' +
        '<span>Скачать</span>' +
      '</div>'
    );
    button.on('hover:focus', cancelCardAutostart);
    button.on('hover:enter', function (event) {
      cancelCardAutostart();
      if (event && event.stopPropagation) event.stopPropagation();
      if (event && event.preventDefault) event.preventDefault();
      showCardDownloadMenu(card);
    });
    var options = body.find('.full-start-new__buttons .button--options');
    if (options.length) options.before(button);
    else body.find('.full-start-new__buttons').append(button);
  }

  function bindLocalFullCard() {
    if (localFullBound || !window.Lampa || !Lampa.Listener) return;
    localFullBound = true;
    Lampa.Listener.follow('full', function (event) {
      if (!event || event.type !== 'complite') return;
      hideEntryStatus();
      var card = localHistoryRehydrate(event.data && event.data.movie);
      if (!card) return;
      // A fresh card must not reuse the episode captured on a previous one.
      state.localEpisode = null;
      state.localEpisodeCard = null;
      state.autoStartCanceled = false;
      var body = event.body || $(document);
      addFullAutoplayButton(card, body);
      addFullDownloadButton(card, body);
      if (!card._local) {
        maybeAddLocalMatch(card, body);
        return;
      }
      // A genuinely local-only card (unidentified file) must have exactly one
      // source.  A normal TMDB card that merely also exists on disk keeps its
      // online sources; the local file is added as one more viewing option.
      var localOnly = String(card.source || '') === LOCAL_FULL_SOURCE ||
        String(card.id || '').indexOf('local-') === 0;
      body.find('.button--local-play, .button--local-source').remove();
      var button = $(
        '<div class="full-start__button selector ' +
          (localOnly ? 'button--local-play' : 'button--local-source') + '">' +
          '<svg><use xlink:href="#sprite-play"></use></svg>' +
          '<span>Локальный</span>' +
        '</div>'
      );
      button.on('hover:enter', function (context) {
        playLocalCard(card, context && typeof context === 'object' ? context : {});
      });
      if (!localOnly) {
        var list = body.find('.buttons--container');
        if (list.length) list.append(button);
        else body.find('.full-start-new__buttons').append(button);
        body.find('.full-start-new__buttons .button--play').removeClass('hide');
        return;
      }
      // Lampa's Watch handler triggers a single source directly, so the Watch
      // button becomes the local player without a fragile click-handler
      // override.
      body.find('.buttons--container > .full-start__button').not('.button--local-play').addClass('hide');
      body.find('.buttons--container').append(button);
      body.find('.full-start-new__buttons .button--play').removeClass('hide');
      // Some extensions append their own source buttons after the
      // "complite" event.  Re-apply the single-source rule on the next
      // tick so the local action stays the only real choice.
      setTimeout(function () {
        body.find('.buttons--container > .full-start__button').not('.button--local-play').addClass('hide');
        if (!body.find('.buttons--container > .button--local-play').length) {
          body.find('.buttons--container').append(button);
        }
        body.find('.full-start-new__buttons .button--play').removeClass('hide');
      }, 0);
    });
  }

  function openCanonicalFull(kind, tmdbid, title) {
    if (!window.Lampa || !Lampa.Activity) return;
    Lampa.Activity.push({
      url: '',
      title: title || '',
      component: 'full',
      method: kind === 'series' ? 'tv' : 'movie',
      id: String(tmdbid),
      source: 'tmdb',
      page: 1
    });
  }

  function openLocalFull(kind, item) {
    if (!window.Lampa || !Lampa.Activity) return;
    if (!registerLocalFullSource()) {
      if (item && item.is_dir) openLibraryBrowse(kind, item);
      else playLibraryItem(kind, item, getToken());
      return;
    }
    var card = libraryLocalCard(kind, item);
    showEntryStatus('Открываю карточку…');
    Lampa.Activity.push({
      url: '',
      title: card.title,
      component: 'full',
      method: card.media_type === 'tv' ? 'tv' : 'movie',
      id: card.id,
      card: card,
      source: LOCAL_FULL_SOURCE,
      page: 1
    });
  }

  // A library item opens the same page as the online catalogue.  Only items
  // that cannot be matched to TMDB fall back to the local-only card.
  function openLibraryFull(kind, item) {
    if (!window.Lampa || !Lampa.Activity || !item) return;
    if (item.collection) {
      openLibraryBrowse(kind, item);
      return;
    }
    var card = libraryLocalCard(kind, item);
    var local = card._local || {};
    var tmdbid = String(local.tmdbid || '').replace(/\D/g, '');
    if (tmdbid) {
      openCanonicalFull(kind, tmdbid, card.title);
      return;
    }
    showEntryStatus('Определяю фильм…');
    libraryTmdbResolve({
      kind: kind,
      title: local.title || card.title || '',
      year: local.year || '',
      tmdbid: '',
      imdbid: local.imdbid || ''
    }, function (method, id) {
      hideEntryStatus();
      if (id) {
        openCanonicalFull(kind, id, card.title);
        return;
      }
      openLocalFull(kind, item);
    });
  }

  function openLibraryBrowse(kind, item) {
    if (!window.Lampa || !Lampa.Activity) return;
    browseRequest = {
      kind: kind,
      path: (item && item.rel) || '',
      item: item || null
    };
    Lampa.Activity.push({
      url: '',
      title: (item && item.name) || libraryRootName(kind),
      component: BROWSE_COMPONENT,
      page: 1
    });
  }

  function BrowseComponent(object) {
    var scroll = new Lampa.Scroll({ mask: true, over: true, step: 220 });
    var html = $('<div class="media-downloads media-library media-browse"></div>');
    var head = $('<div class="media-downloads__head"></div>');
    var title = $('<div class="media-downloads__title">Медиатека</div>');
    var hint = $('<div class="media-downloads__hint"></div>');
    var list = $('<div class="media-dl-list"></div>');
    var request = browseRequest || { kind: 'movies', path: '' };
    var kind = request.kind === 'series' ? 'series' : 'movies';
    var path = String(request.path || '').replace(/^\/+|\/+$/g, '');
    var data = { items: [], breadcrumbs: [], parent: null };
    var last = null;
    var selectedKey = '';
    var timer = null;
    var loading = false;

    head.append(title).append(hint);
    scroll.append(list);
    scroll.minus(head[0]);
    html.append(head).append(scroll.render());

    function setHint(text) {
      hint.text(text);
    }

    function isActiveScreen() {
      try {
        var active = Lampa.Activity.active();
        return !!(active && active.component === BROWSE_COMPONENT);
      } catch (e) {
        return false;
      }
    }

    function focusTarget(target) {
      if (!target) return;
      var element = target.jquery ? target[0] : target;
      if (!element) return;
      last = element;
      try { Lampa.Controller.focus(element); } catch (e) {}
      try { scroll.update($(element)); } catch (e) {}
    }

    function moveFocus(delta) {
      var items = list.find('.media-dl-item');
      if (!items.length) return;
      var current = last ? items.index(last) : -1;
      if (current < 0) current = 0;
      var next = current + delta;
      if (next < 0) {
        try { Lampa.Controller.toggle('head'); } catch (e) {}
        return;
      }
      if (next >= items.length) return;
      focusTarget(items.get(next));
    }

    function currentFolderItem() {
      var name = path;
      if (data.breadcrumbs && data.breadcrumbs.length) {
        name = data.breadcrumbs[data.breadcrumbs.length - 1].name;
      }
      var parts = libraryNameParts(name);
      return {
        name: name,
        rel: path,
        parent: String(data.parent || ''),
        is_dir: true,
        kind: 'folder',
        collection: Boolean(data.collection),
        title: parts.title,
        year: parts.year,
        tmdbid: parts.tmdbid,
        imdbid: parts.imdbid,
        season: librarySeasonNumber(kind, { rel: path, name: name }),
        play_rel: ''
      };
    }

    function buildActionRow(label, subtitle, handler) {
      var row = $('<div class="media-dl-item media-lib-action selector"></div>');
      row.append($('<div class="media-dl-item__title"></div>').text(label));
      if (subtitle) {
        row.append($('<div class="media-dl-item__meta"></div>').append($('<span></span>').text(subtitle)));
      }
      row.on('hover:focus', function () {
        last = this;
        try { scroll.update($(this)); } catch (e) {}
      });
      row.on('hover:enter', handler);
      return row;
    }

    function buildItemRow(item) {
      var key = item.rel;
      var row = $('<div class="media-dl-item selector"></div>').attr('data-key', key);
      var top = $('<div class="media-dl-item__top"></div>');
      top.append($('<div class="media-dl-item__title"></div>').text(item.name));
      top.append(
        $('<div class="media-dl-item__badge"></div>')
          .addClass(item.is_dir ? 'done' : 'active')
          .text(item.is_dir ? 'Папка' : 'Видео')
      );
      row.append(top);

      var meta = $('<div class="media-dl-item__meta"></div>');
      var parts = [];
      if (item.is_dir && item.videos) {
        parts.push(item.videos + ' ' + plural(item.videos, 'видео', 'видео', 'видео'));
      }
      if (item.size) parts.push(mediaBytes(item.size));
      if (item.season) parts.push('S' + pad(item.season));
      if (item.episode) parts.push('E' + pad(item.episode));
      if (item.subtitles && item.subtitles.length) {
        parts.push(item.subtitles.length + ' ' + plural(item.subtitles.length, 'субтитр', 'субтитра', 'субтитров'));
      }
      if (item.title && item.title !== item.name && item.year) {
        parts.push(item.title + ' (' + item.year + ')');
      }
      for (var i = 0; i < parts.length; i++) meta.append($('<span></span>').text(parts[i]));
      row.append(meta);

      row.on('hover:focus', function () {
        last = this;
        selectedKey = key;
        try { scroll.update($(this)); } catch (e) {}
      });
      row.on('hover:enter', function () {
        if (item.is_dir) navigate(item.rel);
        else openLibraryFull(kind, item);
      });
      row.on('hover:long', function () {
        openLibraryActions(kind, item);
      });
      row.on('contextmenu', function (event) {
        event.preventDefault();
        openLibraryActions(kind, item);
      });
      return row;
    }

    function navigate(newPath) {
      path = String(newPath || '').replace(/^\/+|\/+$/g, '');
      selectedKey = '';
      last = null;
      load();
    }

    function renderList() {
      list.empty();
      if (path) {
        var folder = currentFolderItem();
        list.append(buildActionRow(
          '⚙ Действия с папкой',
          folder.name,
          function () { openLibraryActions(kind, folder); }
        ));
        list.append(buildActionRow(
          '↑ Наверх',
          data.parent === null ? 'Корень медиатеки' : data.parent,
          function () { navigate(data.parent || ''); }
        ));
      }
      list.append(buildActionRow(
        '＋ Новая папка здесь',
        path || 'Корень медиатеки',
        function () {
          createLibraryFolder(kind, path, function () { load(); });
        }
      ));
      if (kind === 'series' && path && !librarySeasonNumber(kind, { rel: path })) {
        list.append(buildActionRow(
          '📁 Разложить серии по папкам сезонов',
          'Season 01, Season 02, …',
          function () {
            var token = getToken();
            if (!token) {
              ensureAuth(function () { load(); });
              return;
            }
            api(
              '/library/organize_seasons',
              { type: 'series', name: path },
              token,
              function (err, result) {
                if (err) {
                  toast('Не удалось разложить: ' + (err.message || 'ошибка'), 6000);
                  return;
                }
                var moved = Number(result && result.result && result.result.moved) || 0;
                toast(moved ? ('Перенесено серий: ' + moved) : 'Все серии уже в папках сезонов', 4000);
                refreshAfterLibraryChange({ action: 'organize', kind: kind, rel: path });
              }
            );
          }
        ));
      }

      var visible = [];
      var items = data.items || [];
      for (var i = 0; i < items.length; i++) {
        if (items[i].kind === 'subtitle') continue;
        visible.push(items[i]);
      }
      for (var j = 0; j < visible.length; j++) {
        list.append(buildItemRow(visible[j]));
      }
      if (!visible.length) {
        list.append(
          $('<div class="media-lib-empty"></div>').text(
            path ? 'В этой папке пусто' : 'Медиатека пуста'
          )
        );
      }

      var target = null;
      if (selectedKey) {
        target = list.find('.media-dl-item[data-key="' + selectedKey + '"]')[0] || null;
      }
      if (!target) target = list.find('.media-dl-item')[0] || null;
      if (target) {
        last = target;
        if (isActiveScreen() && controllerName() === 'content') focusTarget(target);
      }
      setHint(path || 'Корень медиатеки');
    }

    function load() {
      if (loading) return;
      var token = getToken();
      if (!token) {
        list.empty();
        var box = $('<div class="media-dl-empty"></div>');
        box.append($('<div class="media-dl-empty__title"></div>').text('Нужен PIN'));
        box.append($('<div class="media-dl-empty__text"></div>').text('Введите PIN, чтобы открыть медиатеку.'));
        var button = $('<div class="button selector media-dl-auth">Ввести PIN</div>');
        button.on('hover:enter', function () { ensureAuth(function () { load(); }); });
        box.append(button);
        list.append(box);
        last = button[0];
        setHint('доступ по PIN');
        return;
      }
      loading = true;
      setHint('загрузка…');
      getApi(
        '/library/browse?type=' + encodeURIComponent(kind) +
          '&path=' + encodeURIComponent(path),
        token,
        function (err, result) {
          loading = false;
          if (err) {
            if (err.status === 401) {
              clearToken();
              load();
              return;
            }
            setHint('не удалось открыть: ' + (err.message || 'сеть'));
            return;
          }
          data = result || { items: [], breadcrumbs: [], parent: null };
          renderList();
        }
      );
    }

    function stopTimer() {
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
    }

    function startTimer() {
      stopTimer();
      load();
      timer = setInterval(load, 15000);
    }

    this.create = function () {
      injectDownloadsStyle();
      try { scroll.minus(head[0]); } catch (e) {}
      this.activity.loader(false);
      this.activity.toggle();
      try { Lampa.Layer.update(); } catch (e) {}
      return this.render();
    };

    this.resize = function () {
      try { scroll.minus(head[0]); } catch (e) {}
      try { Lampa.Layer.update(); } catch (e) {}
    };

    this.render = function () {
      return html;
    };

    this.start = function () {
      Lampa.Controller.add('content', {
        link: this,
        toggle: function () {
          try { Lampa.Controller.collectionSet(scroll.render()); } catch (e) {}
          try { Lampa.Controller.collectionFocus(last || false, scroll.render()); } catch (e) {}
        },
        left: function () {
          Lampa.Controller.toggle('menu');
        },
        right: function () {
          moveFocus(1);
        },
        up: function () {
          if (!last || list.find('.media-dl-item').index(last) <= 0) Lampa.Controller.toggle('head');
          else moveFocus(-1);
        },
        down: function () {
          moveFocus(1);
        },
        back: function () {
          if (path) navigate(data.parent || '');
          else Lampa.Activity.backward();
        }
      });
      Lampa.Controller.toggle('content');
      try { scroll.minus(head[0]); } catch (e) {}
      try { Lampa.Layer.update(); } catch (e) {}
      browseReload = load;
      browseNavigate = navigate;
      startTimer();
    };

    this.pause = function () {
      stopTimer();
    };

    this.stop = function () {
      stopTimer();
    };

    this.destroy = function () {
      stopTimer();
      if (browseReload === load) browseReload = null;
      if (browseNavigate === navigate) browseNavigate = null;
      try { scroll.destroy(); } catch (e) {}
      html.remove();
    };
  }

  function registerLibraryComponent() {
    if (!window.Lampa || !Lampa.Component) return;
    try {
      if (!Lampa.Component.get || !Lampa.Component.get(LIBRARY_COMPONENT)) {
        Lampa.Component.add(LIBRARY_COMPONENT, LibraryComponent);
      }
    } catch (e) {}
    try {
      if (!Lampa.Component.get || !Lampa.Component.get(BROWSE_COMPONENT)) {
        Lampa.Component.add(BROWSE_COMPONENT, BrowseComponent);
      }
    } catch (e) {}
  }

  function addDownloadsMenu() {
    if (addDownloadsMenu.done) return;
    if (!window.Lampa || !Lampa.Menu || !Lampa.Menu.addButton) return;
    addDownloadsMenu.done = true;
    var icon =
      '<svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg">' +
        '<path d="M12 3v10m0 0 4-4m-4 4-4-4M5 17v1.5A2.5 2.5 0 0 0 7.5 21h9a2.5 2.5 0 0 0 2.5-2.5V17" ' +
        'stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>' +
      '</svg>';
    Lampa.Menu.addButton(icon, 'Скачивания', function () {
      try { Lampa.Menu.close(); } catch (e) {}
      Lampa.Activity.push({
        url: '',
        title: 'Скачивания',
        component: DOWNLOADS_COMPONENT,
        page: 1
      });
    });

    var libraryIcon =
      '<svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg">' +
        '<path d="M4 5.5A1.5 1.5 0 0 1 5.5 4H9l2 2h7.5A1.5 1.5 0 0 1 20 7.5v9A1.5 1.5 0 0 1 18.5 18h-13A1.5 1.5 0 0 1 4 16.5v-11Z" ' +
        'stroke="currentColor" stroke-width="1.7" stroke-linejoin="round"/>' +
      '</svg>';
    Lampa.Menu.addButton(libraryIcon, 'Медиатека', function () {
      try { Lampa.Menu.close(); } catch (e) {}
      Lampa.Activity.push({
        url: '',
        title: 'Медиатека',
        component: LIBRARY_COMPONENT,
        page: 1
      });
    });

    var autoplayIcon =
      '<svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg">' +
        '<path d="M12 15.2a3.2 3.2 0 1 0 0-6.4 3.2 3.2 0 0 0 0 6.4Z" ' +
        'stroke="currentColor" stroke-width="1.7"/>' +
        '<path d="M19.4 13.5a7.7 7.7 0 0 0 0-3l1.7-1.3-1.8-3.1-2 .8a7.6 7.6 0 0 0-2.6-1.5L14.4 3h-3.6l-.3 2.4a7.6 7.6 0 0 0-2.6 1.5l-2-.8-1.8 3.1 1.7 1.3a7.7 7.7 0 0 0 0 3l-1.7 1.3 1.8 3.1 2-.8a7.6 7.6 0 0 0 2.6 1.5l.3 2.4h3.6l.3-2.4a7.6 7.6 0 0 0 2.6-1.5l2 .8 1.8-3.1-1.7-1.3Z" ' +
        'stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/>' +
      '</svg>';
    Lampa.Menu.addButton(autoplayIcon, 'Автозапуск', function () {
      try { Lampa.Menu.close(); } catch (e) {}
      openAutoplaySettings();
    });
  }

  function installDownloads() {
    registerDownloadsComponent();
    registerLibraryComponent();
    registerLocalFullSource();
    patchTmdbLocalSeasons();
    if (window.appready) addDownloadsMenu();
    try {
      Lampa.Listener.follow('app', function (event) {
        if (event && event.type === 'ready') addDownloadsMenu();
      });
    } catch (e) {}
  }

  // ------------------------------------------------------------------
  // sound / transcoding
  // ------------------------------------------------------------------

  function enableTranscoding() {
    // The TorrServer container now has a GStreamer build.  Turn the Lampa
    // option on unless the user explicitly disabled it.
    try {
      if (window.Lampa && Lampa.Storage) {
        var current = null;
        try { current = localStorage.getItem('torrserver_gts'); } catch (e) {}
        if (current === null) Lampa.Storage.set('torrserver_gts', true);
      }
    } catch (e) {}
  }

  function ensureSound() {
    try {
      var video = Lampa.PlayerVideo && Lampa.PlayerVideo.video ? Lampa.PlayerVideo.video() : null;
      if (!video) return;

      if (video.muted) video.muted = false;

      var stored = null;
      try { stored = localStorage.getItem('player_volume'); } catch (e) {}
      if ((stored === null || stored === '') && (!video.volume || video.volume === 0)) {
        if (Lampa.PlayerVideo.volume) Lampa.PlayerVideo.volume(1);
        else video.volume = 1;
      }

      // Some TV WebViews expose audioTracks but start with every track off.
      if (video.audioTracks && video.audioTracks.length) {
        var enabled = false;
        for (var i = 0; i < video.audioTracks.length; i++) {
          if (video.audioTracks[i].enabled) enabled = true;
        }
        if (!enabled) video.audioTracks[0].enabled = true;
      }
    } catch (e) {}
  }

  function bindSoundUnlock() {
    if (state.soundBound) return;
    state.soundBound = true;
    var unlock = function () { ensureSound(); };
    document.addEventListener('click', unlock, true);
    document.addEventListener('keydown', unlock, true);
  }

  // ------------------------------------------------------------------
  // player UI
  // ------------------------------------------------------------------

  function removeLegacyFloat() {
    var floating = document.querySelector('.media-dl-float');
    if (floating && floating.parentNode) floating.parentNode.removeChild(floating);
  }

  function downloadButton() {
    var button = $(
      '<div class="button selector media-dl-button">' +
        '<svg viewBox="0 0 21 21" fill="none" xmlns="http://www.w3.org/2000/svg">' +
          '<path d="M10.5 3.2v8.4m0 0 3.2-3.2m-3.2 3.2L7.3 8.4M4.2 14.2v1.6a2.2 2.2 0 0 0 2.2 2.2h8.2a2.2 2.2 0 0 0 2.2-2.2v-1.6" ' +
          'stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>' +
        '</svg>' +
        '<div class="tooltip">Скачать</div>' +
      '</div>'
    );
    button.on('hover:enter', function (event) {
      if (event) event.stopPropagation();
      requestDownload();
    });
    return button;
  }

  function addPlayerUi() {
    removeLegacyFloat();
    if (!hasTorrent()) return;

    try {
      var panel = Lampa.PlayerPanel && Lampa.PlayerPanel.render();
      if (!panel || !panel.length) {
        if (state.uiRetries < 12) {
          state.uiRetries++;
          setTimeout(addPlayerUi, 250);
        }
        return;
      }
      if (panel.find('.media-dl-button').length) return;

      var left = panel.find('.player-panel__line-two .player-panel__left');
      if (!left.length) left = panel.find('.player-panel__line-two');
      if (!left.length) return;

      var group = $('<div class="player-panel__box-buttons media-dl-buttons"></div>').append(downloadButton());
      left.append(group);

      // Refresh the controller collection so the new .selector is reachable
      // with the remote without closing/reopening the panel.
      try {
        if (Lampa.PlayerPanel.visibleStatus && Lampa.PlayerPanel.visibleStatus()) {
          Lampa.Controller.collectionSet(panel);
        }
      } catch (e) {}
    } catch (e) {
      console.warn('media: player panel', e);
    }
  }

  function removePlayerUi() {
    removeLegacyFloat();
    state.uiRetries = 0;
    try {
      if (window.Lampa && Lampa.PlayerPanel) {
        var panel = Lampa.PlayerPanel.render();
        if (panel) panel.find('.media-dl-buttons, .media-dl-button').remove();
      }
    } catch (e) {}
  }

  // ------------------------------------------------------------------
  // parser: several queries, merged and ranked
  // ------------------------------------------------------------------

  function currentSearchSeason(params) {
    // An explicit "S05" in the query string wins.
    var card = params.movie || {};
    var match = String(params.search || '').match(/\bs(\d{1,2})\b/i);
    if (match) return parseInt(match[1], 10) || null;

    // Then the season chosen for this playback by resolveSeriesTarget.  This
    // must come before Lampa's Activity, because the full card leaves
    // active.season on the last season even when we start from S01E01.
    if (state.episodeContext && state.episodeContext.season) {
      return Number(state.episodeContext.season) || null;
    }

    // Only trust Activity when it names a concrete episode as well.
    try {
      var active = Lampa.Activity.active();
      if (active && (active.season !== undefined && active.season !== null && active.season !== '') &&
          (active.episode !== undefined && active.episode !== null && active.episode !== '')) {
        return parseInt(active.season, 10) || null;
      }
    } catch (e) {}

    if (card.number_of_seasons && Number(card.number_of_seasons) === 1) return 1;
    return null;
  }

  function romanToArabic(text) {
    var map = { I: 1, V: 5, X: 10, L: 50, C: 100 };
    return String(text || '').replace(/\b[IVXLC]{1,6}\b/g, function (token) {
      var total = 0;
      for (var i = 0; i < token.length; i++) {
        var cur = map[token[i]] || 0;
        var next = map[token[i + 1]] || 0;
        total += cur < next ? -cur : cur;
      }
      return total > 0 && total <= 100 ? String(total) : token;
    });
  }

  function arabicToRoman(text) {
    var table = [
      [10, 'X'], [9, 'IX'], [5, 'V'], [4, 'IV'], [1, 'I']
    ];
    return String(text || '').replace(/\b(\d{1,2})\b/g, function (match, digits) {
      var number = parseInt(digits, 10);
      if (!number || number > 20) return match;
      var out = '';
      for (var i = 0; i < table.length; i++) {
        while (number >= table[i][0]) {
          out += table[i][1];
          number -= table[i][0];
        }
      }
      return out || match;
    });
  }

  function articleVariants(text) {
    var value = String(text || '').replace(/\s+/g, ' ').trim();
    var out = [];
    if (!value) return out;
    var stripped = value.replace(/^(the|a|an)\s+/i, '');
    if (stripped !== value) out.push(stripped);
    else if (/^[A-Za-z]/.test(value)) out.push('the ' + value);
    return out;
  }

  function synonymVariants(text) {
    var value = String(text || '').replace(/\s+/g, ' ').trim();
    var out = [];
    if (!value) return out;
    var parts = value.split(/\s*[:\-–—]\s+/);
    if (parts.length > 1 && parts[0].length >= 2) out.push(parts[0]);
    var clean = value
      .replace(/\s*[\(\[\{][^\)\]\}]*[\)\]\}]\s*/g, ' ')
      .replace(/\s+/g, ' ')
      .trim();
    if (clean && clean !== value) out.push(clean);
    return out;
  }

  function searchQueries(params) {
    var card = params.movie || {};
    var season = currentSearchSeason(params);
    var suffix = season ? ' S' + pad(season) : '';
    var base = String(params.search || '').replace(/\s+/g, ' ').trim();
    var year = String(card.release_date || card.first_air_date || '').slice(0, 4);
    var originals = [card.original_name, card.original_title];
    var localized = [card.title, card.name];
    var titles = [];
    var buckets = {
      base: [], original: [], localized: [], synonyms: [],
      translit: [], numerals: [], articles: [], season: [], year: []
    };

    function addTitle(value) {
      value = String(value || '').replace(/\s+/g, ' ').trim();
      if (!value) return;
      var key = value.toLowerCase();
      for (var i = 0; i < titles.length; i++) {
        if (titles[i].toLowerCase() === key) return;
      }
      titles.push(value);
    }

    function push(bucket, value) {
      value = String(value || '').replace(/\s+/g, ' ').trim();
      if (!value) return;
      var key = value.toLowerCase();
      var list = buckets[bucket] || [];
      for (var i = 0; i < list.length; i++) {
        if (list[i].toLowerCase() === key) return;
      }
      list.push(value);
      buckets[bucket] = list;
    }

    addTitle(base);
    for (var o = 0; o < originals.length; o++) addTitle(originals[o]);
    for (var l = 0; l < localized.length; l++) addTitle(localized[l]);

    push('base', base);

    // Foreign indexers index the original (usually English) title, while
    // other indexers may use the Russian one.  Search both early so a great
    // release on either side is not missed just because the first query was
    // "good enough".
    for (var oi = 0; oi < originals.length; oi++) {
      var original = originals[oi];
      if (!original) continue;
      push('original', original);
      push('original', original + suffix);
      if (season) {
        push('season', original + ' season ' + Number(season));
        push('season', original + ' S' + pad(season));
      }
      if (year) push('year', original + ' ' + year);
    }

    for (var li = 0; li < localized.length; li++) {
      var title = localized[li];
      if (!title) continue;
      push('localized', title);
      push('localized', title + suffix);
      if (season) {
        push('season', title + ' ' + Number(season) + ' сезон');
        push('season', title + ' season ' + Number(season));
      }
      if (year) push('year', title + ' ' + year);
    }

    for (var ti = 0; ti < titles.length; ti++) {
      var value = titles[ti];

      var synonyms = synonymVariants(value);
      for (var si = 0; si < synonyms.length; si++) push('synonyms', synonyms[si]);

      var latin = translit(value);
      if (latin && latin !== value) {
        push('translit', latin);
        if (season) push('translit', latin + suffix);
      }

      var roman = romanToArabic(value);
      if (roman && roman !== value) push('numerals', roman);
      var arabic = arabicToRoman(value);
      if (arabic && arabic !== value) push('numerals', arabic);
      var romanLatin = romanToArabic(latin);
      if (romanLatin && romanLatin !== latin) push('numerals', romanLatin);
      var arabicLatin = arabicToRoman(latin);
      if (arabicLatin && arabicLatin !== latin) push('numerals', arabicLatin);

      var articles = articleVariants(value);
      for (var ai = 0; ai < articles.length; ai++) push('articles', articles[ai]);
    }

    var cfg = loadQueryConfig();
    var queries = [];

    function add(value) {
      value = String(value || '').replace(/\s+/g, ' ').trim();
      if (!value) return;
      var key = value.toLowerCase();
      for (var i = 0; i < queries.length; i++) {
        if (queries[i].toLowerCase() === key) return;
      }
      queries.push(value);
    }

    for (var ki = 0; ki < cfg.order.length; ki++) {
      var bucketKey = cfg.order[ki];
      if (!cfg.enabled[bucketKey]) continue;
      var list = buckets[bucketKey] || [];
      for (var qi = 0; qi < list.length; qi++) add(list[qi]);
    }

    if (!queries.length) add(base);
    return queries.slice(0, 14);
  }

  /**
   * Decide whether the first (title-only) query already produced enough
   * usable releases.  If so we skip the extra priority-list queries, which
   * keeps common titles fast and stops hammering 15+ trackers for every card.
   */
  function resultsGoodEnough(results, params) {
    if (!results || !results.length) return false;
    var card = params.movie || {};
    var context = state.episodeContext;
    var prefs = autoplayPrefsFor(card);
    var strong = 0;
    var russianStrong = 0;
    var foreignStrong = 0;
    var prefStrong = 0;
    var qualityStrong = 0;
    var seedStrong = 0;
    var audioTagged = false;
    var seedReported = false;

    function qualityMatches(text) {
      var value = normalizeText(text);
      var has4320 = /4320p|\b8k\b/.test(value);
      var has2160 = /2160p|\b4k\b|uhd/.test(value) || has4320;
      var has1440 = /1440p|\b2k\b|qhd/.test(value);
      if (prefs.quality === 'any') return true;
      if (prefs.quality === '2160p') return has2160;
      if (prefs.quality === '1440p') return has1440 || has2160;
      if (prefs.quality === '720p') return /720p/.test(value);
      if (prefs.quality === 'best') {
        return has2160 || has1440 || /1080p|720p/.test(value);
      }
      return /1080p/.test(value);
    }

    function countHealth(element) {
      var raw = String(element.Title || '');
      var seeds = parseInt(element.Seeders, 10);
      if (!isNaN(seeds)) {
        seedReported = true;
        if (seeds >= 5) seedStrong++;
      }
      var rus = RUS_AUDIO_RE.test(raw);
      var foreign = FOREIGN_AUDIO_RE.test(raw);
      if (rus || foreign) audioTagged = true;
      if (rus) russianStrong++;
      if (foreign && !rus) foreignStrong++;
      if (prefs.audio !== 'any' && releaseAudioMatches(raw, card, prefs.audio)) prefStrong++;
      if (qualityMatches(raw)) qualityStrong++;
    }

    for (var i = 0; i < results.length; i++) {
      var element = results[i] || {};
      if (relevanceScore(element, card) < 0.55) continue;

      if (context && context.season) {
        var season = Number(context.season);
        var episode = Number(context.episode) || 1;
        var pack = torrentPackInfo(element.Title);
        var covered = false;

        if (pack) {
          var seasonTo = pack.seasonTo === null || pack.seasonTo === undefined
            ? pack.season : pack.seasonTo;
          covered = pack.season === null ||
            (season >= pack.season && season <= seasonTo);
        } else {
          var norm = normalizeText(element.Title);
          covered = new RegExp('s' + pad(season) + '[\\s._-]*e' + pad(episode) + '(?![0-9])').test(norm) ||
                    new RegExp('\\b' + season + 'x' + pad(episode) + '\\b').test(norm);
        }

        if (!covered) continue;
        strong++;
        countHealth(element);
      } else {
        strong++;
        countHealth(element);
      }
    }

    // Keep searching the other title variants until we have a handful of
    // real matches, at least one release that fits the saved voice-over and
    // quality, and at least one healthy (seeded) release.  Without this the
    // first query can look "good enough" and hide the better release.
    if (seedReported && seedStrong < 1) return false;

    if (prefs.audio === 'ru' && !isRussianOrigin(card) && russianStrong < 1) return false;
    if (prefs.audio === 'original' && !isRussianOrigin(card) && audioTagged && foreignStrong < 1) return false;
    if (prefs.audio !== 'ru' && prefs.audio !== 'original' && prefs.audio !== 'any' &&
        !isRussianOrigin(card) && audioTagged && prefStrong < 1) return false;

    if (context && context.season) {
      if (strong < 4) return false;
      if (qualityStrong < 1) return false;
      return true;
    }

    if (strong < 6) return false;
    if (qualityStrong < 1) return false;
    return true;
  }

  function cloneParams(params, query) {
    var clone = {};
    for (var key in params) {
      if (Object.prototype.hasOwnProperty.call(params, key)) clone[key] = params[key];
    }
    clone.search = query;
    clone.__mediaNoExpand = true;
    return clone;
  }

  function mergeTorrentResults(groups) {
    var map = {};
    var order = [];

    function keyOf(item) {
      // The same release is often returned by the built-in scraper and by
      // Torznab indexers.  Collapse those duplicates by release name + size,
      // keeping the healthiest copy below.
      var titleKey = normalizeText(item.Title);
      if (titleKey) return 't:' + titleKey + '|' + String(item.Size || item.size || '');
      var source = String(item.MagnetUri || item.Link || '');
      var hashMatch = source.match(/btih:([a-z0-9]+)/i);
      if (hashMatch) return 'h:' + hashMatch[1].toLowerCase();
      return 'u:' + source.toLowerCase();
    }

    for (var g = 0; g < groups.length; g++) {
      var items = groups[g] || [];
      for (var i = 0; i < items.length; i++) {
        var item = items[i];
        var key = keyOf(item);
        if (!map[key]) {
          map[key] = item;
          order.push(key);
        } else {
          var prev = map[key];
          var nextSeeds = parseInt(item.Seeders || 0, 10) || 0;
          var prevSeeds = parseInt(prev.Seeders || 0, 10) || 0;
          if (nextSeeds > prevSeeds) {
            map[key] = item;
          } else if (nextSeeds === prevSeeds && !prev.MagnetUri && item.MagnetUri) {
            map[key] = item;
          }
        }
      }
    }

    return order.map(function (key) { return map[key]; });
  }

  // ------------------------------------------------------------------
  // Torrent source: online / offline XML dump / automatic fallback
  // ------------------------------------------------------------------

  var SOURCE_MODE_KEY = 'media_source_mode';
  var SOURCE_MODES = ['auto', 'online', 'dump'];
  var SOURCE_INFO_TTL = 60000;
  var sourceInfo = {
    at: 0,
    loading: false,
    waiters: [],
    trackers: [],
    indexers: 0,
    total: 0
  };

  function torrentSourceMode() {
    try {
      var mode = Lampa.Storage.get(SOURCE_MODE_KEY, 'auto');
      if (SOURCE_MODES.indexOf(mode) >= 0) return mode;
    } catch (e) {}
    return 'auto';
  }

  function sourceModeLabel(mode) {
    if (mode === 'online') return 'Источник: онлайн';
    if (mode === 'dump') return 'Источник: база';
    return 'Источник: авто';
  }

  function sourceTrackersLabel() {
    var list = [];
    var raw = (sourceInfo && sourceInfo.trackers) || [];
    for (var i = 0; i < raw.length; i++) {
      var name = String(raw[i] || '').trim();
      if (name) list.push(name);
    }
    if (!list.length) return '';
    var head = list[0];
    if (list.length > 1) head += ' +' + (list.length - 1);
    return head;
  }

  function sourceBaseLabel(mode) {
    if (mode === 'auto') {
      var base = sourceTrackersLabel();
      return base ? 'база: ' + base : 'онлайн + база';
    }
    if (mode === 'online') {
      if (sourceInfo.indexers > 0) return 'Jackett · ' + sourceInfo.indexers;
      return 'Jackett';
    }
    var trackers = sourceTrackersLabel();
    if (trackers) return trackers;
    if (sourceInfo.total > 0) return sourceInfo.total + ' разд.';
    return 'Jackett';
  }

  function sourceModeTitle(mode) {
    return sourceModeLabel(mode) + ' — ' + sourceBaseLabel(mode);
  }

  function fetchSourceInfo(force, callback) {
    var now = Date.now();
    if (!force && sourceInfo.at && now - sourceInfo.at < SOURCE_INFO_TTL) {
      if (callback) callback();
      return;
    }
    if (sourceInfo.loading) {
      if (callback) sourceInfo.waiters.push(callback);
      return;
    }
    var token = getToken();
    if (!token) {
      if (callback) callback();
      return;
    }
    sourceInfo.loading = true;
    if (callback) sourceInfo.waiters.push(callback);
    getApi('/offline', token, function (err, data) {
      sourceInfo.loading = false;
      if (!err && data) {
        sourceInfo.at = Date.now();
        sourceInfo.trackers = Array.isArray(data.trackers) ? data.trackers : [];
        sourceInfo.indexers = Number(data.indexers) || 0;
        sourceInfo.total = Number(data.total) || 0;
      }
      var waiters = sourceInfo.waiters;
      sourceInfo.waiters = [];
      for (var i = 0; i < waiters.length; i++) {
        try { waiters[i](); } catch (e) {}
      }
    }, 8000);
  }

  function paintSourceSwitch(button) {
    if (!button || !button.length) return;
    var mode = torrentSourceMode();
    button.find('span').text(sourceModeLabel(mode));
    button.find('div').text(sourceBaseLabel(mode));
    button.attr('title', sourceModeTitle(mode));
    button.toggleClass('media-source-switch--dump', mode === 'dump');
    button.toggleClass('media-source-switch--online', mode === 'online');
  }

  function offlineKind(params) {
    var card = params.movie || {};
    return (card.number_of_seasons > 0 || card.original_name) ? 'series' : 'movies';
  }

  function offlineSearchText(params) {
    var card = params.movie || {};
    var value = params.search;
    if (!value) value = card.title || card.name || card.original_title || card.original_name || '';
    return String(value).replace(/\s+/g, ' ').trim();
  }

  function fetchOfflineResults(params, oncomplete, onerror) {
    var search = offlineSearchText(params);
    if (!search) {
      oncomplete({ Results: [] });
      return;
    }
    var path = '/offline/results?q=' + encodeURIComponent(search) +
      '&type=' + encodeURIComponent(offlineKind(params)) +
      '&limit=100';

    getApi(path, getToken(), function (err, data) {
      if (err) {
        if (onerror) onerror(err.message || 'offline');
        else oncomplete({ Results: [] });
        return;
      }
      oncomplete({ Results: (data && data.results) || [] });
    }, 15000);
  }

  function runOnlineWithOffline(original, params, oncomplete, onerror) {
    original.call(Lampa.Parser, params, function (data) {
      var items = (data && data.Results) || [];
      if (items.length) {
        oncomplete(data);
        return;
      }
      fetchOfflineResults(params, oncomplete, function (err) {
        if (onerror) onerror(err);
        else oncomplete({ Results: [] });
      });
    }, function (err) {
      fetchOfflineResults(params, oncomplete, function (offlineError) {
        if (onerror) onerror(err || offlineError);
        else oncomplete({ Results: [] });
      });
    });
  }

  function installSourceSwitchStyles() {
    if (document.getElementById('media-source-switch-style')) return;
    var style = document.createElement('style');
    style.id = 'media-source-switch-style';
    style.textContent =
      '.media-source-switch{flex:0 0 auto;}' +
      '.media-source-switch>span{white-space:nowrap;}' +
      '.media-source-switch>div{max-width:16em;overflow:hidden;' +
      'text-overflow:ellipsis;white-space:nowrap;}' +
      '.media-source-switch--dump>span{font-weight:600;}';
    document.head.appendChild(style);
  }

  function installSourceSwitch(head) {
    if (!head || !head.length) return;
    installSourceSwitchStyles();
    // The filter bar is a flex row inside Lampa's horizontal scroll.  Put the
    // switch into that row so it sits next to the sort/filter buttons instead
    // of becoming a second line under the head.
    var row = head.find('.torrent-filter');
    var host = row.length ? row : head;
    var button = host.find('.media-source-switch');
    if (button.length) {
      paintSourceSwitch(button);
      return;
    }

    button = $('<div class="simple-button simple-button--filter selector media-source-switch"><span></span><div></div></div>');
    paintSourceSwitch(button);
    button.on('hover:enter', function () {
      var mode = torrentSourceMode();
      var next = SOURCE_MODES[(SOURCE_MODES.indexOf(mode) + 1) % SOURCE_MODES.length];
      try { Lampa.Storage.set(SOURCE_MODE_KEY, next); } catch (e) {}
      paintSourceSwitch(button);
      fetchSourceInfo(true, function () { paintSourceSwitch(button); });
      try {
        Lampa.Activity.replace({ page: 1 });
      } catch (e) {}
    });
    host.append(button);
    // The filter controls are usually collected before our button appears.
    // Add it to the active controller collection as well so a remote can
    // reach the source switch, not only a mouse.
    try {
      if (Lampa.Controller && Lampa.Controller.collectionAppend) {
        Lampa.Controller.collectionAppend(button);
      }
    } catch (e) {}
    fetchSourceInfo(false, function () { paintSourceSwitch(button); });
  }

  function installTorrentSourceSwitch() {
    if (!window.Lampa || !Lampa.Listener || !Lampa.Activity) return;
    if (Lampa.Listener.__mediaSourceSwitch) return;
    Lampa.Listener.__mediaSourceSwitch = true;

    function refresh() {
      var active = null;
      try { active = Lampa.Activity.active(); } catch (e) {}
      if (!active || active.component !== 'torrents' || !active.activity) return;
      var slide = active.activity.render();
      if (!slide || !slide.find) return;
      var head = slide.find('.explorer__files-head');
      if (head.length) installSourceSwitch(head);
    }

    function refreshSoon() {
      refresh();
      // The filter row is created a little later than the activity event.
      // A few cheap retries cover both the initial render and a re-search.
      setTimeout(refresh, 350);
      setTimeout(refresh, 1200);
    }

    Lampa.Listener.follow('activity', function (event) {
      if (!event || event.component !== 'torrents') return;
      if (event.type !== 'start' && event.type !== 'create') return;
      setTimeout(refreshSoon, 60);
    });
  }

  function patchParser() {
    if (!window.Lampa || !Lampa.Parser || Lampa.Parser.__mediaPatched) return;
    var original = Lampa.Parser.get;

    Lampa.Parser.get = function (params, oncomplete, onerror) {
      params = params || {};
      var mode = torrentSourceMode();

      if (mode === 'dump') {
        fetchOfflineResults(params, oncomplete, onerror);
        return;
      }

      // A manual/global search must stay exactly as typed: no extra title
      // variants.  The offline dump is still a safe fallback in auto mode.
      if (params.from_search || params.global || params.__mediaNoExpand) {
        if (mode === 'online') return original.apply(this, arguments);
        runOnlineWithOffline(original, params, oncomplete, onerror);
        return;
      }

      var queries = searchQueries(params);
      if (queries.length < 2) {
        if (mode === 'online') return original.apply(this, arguments);
        runOnlineWithOffline(original, params, oncomplete, onerror);
        return;
      }

      var groups = [];
      var finished = false;
      var firstError = null;

      function finish() {
        if (finished) return;
        finished = true;
        var card = params.movie || {};
        var merged = mergeTorrentResults(groups);
        merged.sort(function (a, b) {
          var diff = relevanceScore(b, card) - relevanceScore(a, card);
          if (Math.abs(diff) > 0.001) return diff;
          return seederScore(b) - seederScore(a);
        });

        // Lampa re-sorts series results "last season first" and only renders
        // the first 20 cards.  During one-click auto-play that hides the
        // episode we actually resolved (e.g. S01 while S07 fills the list).
        // Put our best match first and make Lampa keep this order by using a
        // neutral sort key that filter.sort() cannot reorder.
        if (state.autoStage === 'torrents' && state.episodeContext) {
          merged.sort(function (a, b) {
            return scoreTorrent({ element: b }) - scoreTorrent({ element: a });
          });
          try {
            Lampa.Storage.set('torrents_sort', '__media');
          } catch (e) {}
        }

        if (merged.length) {
          oncomplete({ Results: merged });
          return;
        }
        if (mode === 'auto') {
          fetchOfflineResults(params, oncomplete, function (err) {
            if (onerror) onerror(firstError || err);
            else oncomplete({ Results: [] });
          });
          return;
        }
        if (onerror) onerror(firstError || '');
        else oncomplete({ Results: [] });
      }

      function allGroups() {
        var all = [];
        for (var i = 0; i < groups.length; i++) {
          if (groups[i]) all = all.concat(groups[i]);
        }
        return all;
      }

      function collect(list, startIndex, done) {
        if (!list.length) return done();

        var next = 0;
        var active = 0;
        var completed = 0;
        var stopped = false;
        // Keep the extra fallback queries from stampeding Jackett: two or
        // three at a time is enough to hide latency without opening dozens of
        // simultaneous tracker requests.
        var limit = Math.min(3, list.length);

        function finish() {
          if (stopped) return;
          stopped = true;
          done();
        }

        function launch() {
          if (stopped) return;

          while (active < limit && next < list.length) {
            var index = next++;
            var groupIndex = startIndex + index;
            var query = list[index];
            active++;

            function settle() {
              active--;
              completed++;
              if (stopped) return;
              if (completed === list.length) return finish();
              // Stop as soon as a whole batch produced enough usable
              // releases instead of paying for every fallback query.
              if (active === 0 && resultsGoodEnough(allGroups(), params)) return finish();
              launch();
            }

            try {
              original.call(Lampa.Parser, cloneParams(params, query), function (data) {
                groups[groupIndex] = (data && data.Results) || [];
                settle();
              }, function (err) {
                groups[groupIndex] = [];
                firstError = firstError || err;
                settle();
              });
            } catch (e) {
              groups[groupIndex] = [];
              settle();
            }
          }
        }

        launch();
      }

      // Phase 1: the exact Lampa query plus the original title.  Running two
      // searches together covers both the Russian and the original (usually
      // English) release names; more variants would stampede FlareSolverr and
      // make the first search slower without adding coverage.
      var firstBatch = queries.slice(0, Math.min(2, queries.length));
      collect(firstBatch, 0, function () {
        if (finished) return;
        if (resultsGoodEnough(allGroups(), params)) finish();
        else collect(queries.slice(firstBatch.length), firstBatch.length, finish);
      });
    };

    Lampa.Parser.__mediaPatched = true;
  }

  /**
   * Lampa's built-in EpisodeParser misses a lot of real-world names and
   * defaults every series file to season 1 / episode 0.  Replace it with the
   * parser above, keeping Lampa's hash semantics for watch history.
   */
  function patchTorserverParse() {
    if (!window.Lampa || !Lampa.Torserver || Lampa.Torserver.__mediaPatched) return;
    var original = Lampa.Torserver.parse;

    Lampa.Torserver.parse = function (data) {
      data = data || {};
      var movie = data.movie || {};
      var path = String(data.path || data.filename || '');
      var parsed = parseEpisodePath(path);
      var file = path.replace(/_/g, ' ').replace(/\\/g, '/').split('/').filter(Boolean).pop() || path;

      var series = isSeries(movie);
      // A movie file name has no episode semantics: keep Lampa's own hash.
      if (!series && parsed.season === null && parsed.episode === null) {
        return original.apply(this, arguments);
      }

      var result = {
        hash_string: '',
        season: parsed.season,
        episode: parsed.episode,
        serial: !!movie.number_of_seasons || series,
        by_title: false
      };

      if (result.season === null) result.season = movie.number_of_seasons ? 1 : 0;
      if (result.episode === null) {
        var leading = String(data.filename || file).replace(/_/g, ' ').trim().match(/^(\d{1,3})\b/);
        result.episode = leading ? parseInt(leading[1], 10) : 0;
      }

      if (!data.is_file) {
        if (movie.number_of_seasons) {
          result.hash_string = [result.season, result.season > 10 ? ':' : '', result.episode, movie.original_title || movie.title || ''].join('');
          result.by_title = true;
        } else if ((movie.original_title || movie.title) && !result.serial) {
          result.hash_string = movie.original_title || movie.title;
          result.by_title = true;
        } else {
          result.hash_string = data.path || path;
        }
      } else {
        result.hash_string = data.path || path;
      }

      result.hash = Lampa.Utils.hash(result.hash_string);
      return result;
    };

    Lampa.Torserver.__mediaPatched = true;
  }

  // ------------------------------------------------------------------
  // automatic torrent selection
  // ------------------------------------------------------------------

  function qualityPreferenceScore(title, pref) {
    var has4320 = /4320p|\b8k\b/.test(title);
    var has2160 = /2160p|\b4k\b|uhd/.test(title) || has4320;
    var has1440 = /1440p|\b2k\b|qhd/.test(title);
    var has1080 = /1080p/.test(title);
    var has720 = /720p/.test(title);

    if (pref === 'any') return 0;
    if (pref === '2160p') {
      if (has4320) return 70;
      if (has2160) return 65;
      if (has1440) return 8;
      if (has1080) return 18;
      if (has720) return -10;
      return -22;
    }
    if (pref === '1440p') {
      if (has1440) return 62;
      if (has2160) return 30;
      if (has1080) return 12;
      if (has720) return -12;
      return -20;
    }
    if (pref === '720p') {
      if (has720) return 55;
      if (has1080) return 10;
      if (has1440) return -4;
      if (has2160) return -8;
      return -18;
    }
    if (pref === 'best') {
      if (has4320) return 60;
      if (has2160) return 55;
      if (has1440) return 48;
      if (has1080) return 40;
      if (has720) return 18;
      return -12;
    }
    // 1080p
    if (has1080) return 55;
    if (has1440) return 25;
    if (has2160) return 15;
    if (has720) return 6;
    return -20;
  }

  function audioPreferenceScore(raw, card, pref) {
    pref = String(pref || 'ru');
    if (pref === 'any') return 0;
    var langs = releaseLanguageMap(raw);
    var keys = releaseLanguageKeys(raw);
    var russianOrigin = isRussianOrigin(card);

    if (pref === 'ru') {
      if (langs.ru) return 45;
      if (russianOrigin) return 20;
      if (keys.length) return -35;
      return 0;
    }

    if (pref === 'original') {
      var original = originalLanguageOf(card);
      if (russianOrigin) return langs.ru ? 20 : 8;
      if (original && langs[original]) return 45;
      if (!keys.length) return 18;
      // A Russian-only release is a dub, not the original track.
      if (langs.ru && keys.length === 1) return -30;
      if (!langs.ru) return 25;
      return 5;
    }

    if (langs[pref]) return 45;
    if (!keys.length && originalLanguageOf(card) === pref) return 25;
    if (keys.length) return -25;
    return 0;
  }

  function seederScore(element) {
    var seeds = parseInt(element && element.Seeders, 10);
    if (isNaN(seeds) || seeds < 0) seeds = 0;
    var score = Math.min(seeds, 150);
    if (seeds >= 10) score += 8;
    if (seeds >= 30) score += 12;
    if (seeds >= 75) score += 15;
    if (seeds >= 150) score += 15;
    if (seeds === 0) score -= 70;
    return score;
  }

  function scoreTorrent(item, cardOverride, contextOverride) {
    var element = item.element || {};
    var raw = String(element.Title || '');
    var title = normalizeText(raw);
    var card = cardOverride || state.card || {};
    var context = contextOverride !== undefined ? contextOverride : state.episodeContext;
    var score = 0;

    // How well the release name matches the card.  This is the single most
    // important signal: without it a popular but unrelated rip can win.
    score += relevanceScore(element, card) * 140;

    var prefs = autoplayPrefsFor(card);
    score += qualityPreferenceScore(title, prefs.quality);
    if (/bdremux|bluray|webdl|webrip|bdrip|hdtv|dvdrip/.test(title)) score += 8;

    // Fake / unusable releases.
    if (/\b(cam|hdcam|camrip|ts|hdts|tc|telecine|telesync|scr|dvdscr|screener|line)\b/.test(title)) score -= 300;
    if (/\b(sample|trailer|teaser|featurette|interview|bonus|extras?|deleted|behind|making|obzor|reklama|treyler)\b/.test(title)) score -= 260;
    if (/\b3d\b/.test(title)) score -= 60;

    // Audio books, music, documents and soundtracks are never the movie or
    // series the user asked for, but indexers happily return them.
    if (/\b(mp3|flac|lossless|audiobook|fb2|pdf|epub|djvu|soundtrack|ost)\b/.test(title) ||
        /(?:аудиокниг|дискографи|саундтрек)/i.test(raw)) score -= 420;

    // A multi-film pack is fine for a series season, but for a single movie it
    // is almost never what one-click playback should open.
    var pack = /\b(pack|collection|trilogy|quadrilogy|anthology|trilogiya|kollekciya|antologiya)\b/.test(title) ||
               /\b\d{1,2}\s*-\s*\d{1,2}\b/.test(title);
    if (pack && !(context && context.season)) score -= 90;

    // The voice-over chosen during the first-run wizard wins over the
    // default Russian preference.
    score += audioPreferenceScore(raw, card, prefs.audio);

    // Prefer audio that every WebView can decode.  AC3/EAC3/DTS/TrueHD are
    // converted by TorrServer's GStreamer build, but a native AAC track is
    // still cheaper and starts faster.
    if (/\baac\b/.test(title)) score += 10;
    if (/ac3|eac3|dts|truehd|atmos/.test(title)) score -= 4;

    score += seederScore(element);

    var size = (parseInt(element.Size || 0, 10) || 0) / 1073741824;
    if (size >= 0.5 && size <= 25) score += 8;
    if (size > 0 && size < 0.3) score -= 80;
    if (size > 60) score -= 12;
    if (size > 100) score -= 20;

    var year = String(card.release_date || card.first_air_date || '').slice(0, 4);
    if (year && title.indexOf(year) >= 0) score += 15;
    else if (year && /\b(19|20)\d{2}\b/.test(title)) score -= 8;

    if (context && context.season) {
      var season = Number(context.season);
      var episode = Number(context.episode) || 1;
      var packInfo = torrentPackInfo(raw);

      if (packInfo) {
        var seasonTo = packInfo.seasonTo === null || packInfo.seasonTo === undefined
          ? packInfo.season : packInfo.seasonTo;
        var coversSeason = packInfo.season === null ||
          (season >= packInfo.season && season <= seasonTo);
        var exactSeason = packInfo.season !== null && season === packInfo.season;
        var inRange = packInfo.from !== null && packInfo.to !== null &&
          episode >= packInfo.from && episode <= packInfo.to;

        if (packInfo.full && packInfo.season !== null && coversSeason) {
          // A full-series pack that explicitly covers this season is as
          // useful for streaming as a single-season pack, and these are
          // often the best-seeded WEB-DL releases.
          score += 85;
        } else if (packInfo.full) {
          // "All seasons" without a usable range: still better than nothing.
          score += 15;
        } else if (coversSeason) {
          score += exactSeason ? 85 : 55;
        } else {
          score -= 110;
        }

        if (inRange) score += 30;
        else if (!packInfo.unknownRange && coversSeason) score -= 20;
      } else {
        var exact = new RegExp('s' + pad(season) + '[\\s._-]*e' + pad(episode) + '(?![0-9])').test(title) ||
                    new RegExp('\\b' + season + 'x' + pad(episode) + '\\b').test(title);
        var anyEpisode = /s\d{1,2}[\s._-]*e\d{1,3}|\b\d{1,2}x\d{2,3}\b|\be\d{1,3}\b/.test(title);

        if (exact) score += 160;
        else if (anyEpisode) score -= 120;
        else if (new RegExp('s' + pad(season) + '(e|\\b)').test(title)) score += 25;
      }
    }

    return score;
  }

  function scheduleSortRestore() {
    clearTimeout(state.sortRestoreTimer);
    state.sortRestoreTimer = setTimeout(restoreSort, 12000);
  }

  function restoreSort() {
    clearTimeout(state.sortRestoreTimer);
    if (!state.sortRestore) return;
    try {
      if (state.sortRestore.value === null) localStorage.removeItem('torrents_sort');
      else Lampa.Storage.set('torrents_sort', state.sortRestore.value);
    } catch (e) {}
    state.sortRestore = null;
  }

  function pickTorrent() {
    if (state.autoStage !== 'torrents') return;
    var items = state.torrentItems.slice();
    state.torrentItems = [];
    if (!items.length) {
      toast('Не нашёл раздач для автозапуска', 5000);
      clearStage();
      return;
    }

    function seedsOf(item) {
      return parseInt(item && item.element && item.element.Seeders, 10) || 0;
    }

    // For a series, never let a same-named movie win.  Only apply the cut when
    // at least one genuine episodic release is present.
    if (isSeries(state.card)) {
      var episodic = items.filter(function (item) {
        return looksEpisodic(item.element);
      });
      if (episodic.length) items = episodic;
    }

    // If at least one release's leading title is exactly the requested show,
    // drop look-alikes ("Кухня по-турецки", "Императорская кухня",
    // "... итальянская кухня") so a different show cannot win on quality
    // alone.  Fall back to a strong relevance cut when no exact head exists.
    var exact = items.filter(function (item) {
      return exactTitleMatch(item.element, state.card);
    });
    if (exact.length) {
      items = exact;
    } else {
      var strong = items.filter(function (item) {
        return relevanceScore(item.element, state.card) >= 0.9;
      });
      if (strong.length) items = strong;
    }

    // Apply the voice-over chosen in the autoplay settings.  Junk
    // (CAM/audiobooks) is excluded so a bad "Russian" result cannot win just
    // because of its language tag.  For a Russian-made show the original
    // audio is already Russian, so requiring a "RUS"/"MVO" tag would throw
    // away the correct release.
    var prefs = autoplayPrefsFor(state.card);
    function usableAudio(item) {
      var text = normalizeText(item.element && item.element.Title);
      if (/\b(cam|hdcam|camrip|hdts|telesync|telecine|scr|screener)\b/.test(text)) return false;
      if (/\b(mp3|flac|lossless|audiobook|fb2|pdf|epub|soundtrack)\b/.test(text)) return false;
      return relevanceScore(item.element, state.card) >= 0.5;
    }

    if (prefs.audio !== 'any') {
      var audioPreferred = items.filter(function (item) {
        return usableAudio(item) &&
          releaseAudioMatches(String(item.element && item.element.Title || ''), state.card, prefs.audio);
      });
      if (audioPreferred.length) items = audioPreferred;
    }

    // Now that only relevant releases are left, prefer ones that are actually
    // alive.  A well-seeded 1080p release starts in seconds, while a dead 4K
    // one only opens a stalled torrent.
    var healthy = items.filter(function (item) { return seedsOf(item) >= 5; });
    if (healthy.length) {
      items = healthy;
    } else {
      var alive = items.filter(function (item) { return seedsOf(item) >= 1; });
      if (alive.length) items = alive;
    }

    items.sort(function (a, b) {
      var diff = scoreTorrent(b) - scoreTorrent(a);
      if (diff) return diff;
      return seedsOf(b) - seedsOf(a);
    });
    var best = items[0];
    if (!best || !best.item) {
      clearStage();
      return;
    }

    state.currentTorrent = best.element;
    state.preferredTorrent = best.element;
    state.preferredTracker = String(best.element.Tracker || '').trim();
    state.preferredSource = torrentSource(best.element);
    state.card = state.card || best.element.card || null;
    state.fileItems = [];
    setStage('files', 30000);
    var bestSeeds = parseInt(best.element.Seeders, 10) || 0;
    toast(
      'Автозапуск: ' + shortText(best.element.Title, 48) +
        (bestSeeds ? ' · ' + bestSeeds + ' сидов' : ''),
      3500
    );
    state.autoPickAt = Date.now();
    state.autoPickElement = best.element;
    best.item.trigger('hover:enter');
    // Keep a real, understandable sort after auto-pick.  "Popular" sorts
    // series last-season-first and pushes the season we just started out of
    // the first page, which is why a good S01 release looked "missing".
    try { Lampa.Storage.set('torrents_sort', 'Seeders'); } catch (e) {}
    state.sortRestore = null;
  }

  /**
   * Some packs number episodes continuously across seasons (anime, full-series
   * packs).  Convert S05E10 into the absolute episode number when the card
   * exposes per-season episode counts.
   */
  function absoluteEpisode(context) {
    var card = state.card || {};
    var seasons = card.seasons;
    if (!context || !seasons || !seasons.length) return null;
    var want = Number(context.season) || 0;
    var total = 0;
    for (var i = 0; i < seasons.length; i++) {
      var season = seasons[i] || {};
      var number = Number(season.season_number);
      if (!number) continue;
      if (number === want) break;
      if (number < want) total += Number(season.episode_count) || 0;
    }
    return total ? total + (Number(context.episode) || 0) : null;
  }

  function pickFile() {
    if (state.autoStage !== 'files') return;
    var items = state.fileItems.slice();
    state.fileItems = [];
    if (!items.length) {
      toast('В раздаче не нашлись видеофайлы', 5000);
      clearStage();
      return;
    }

    items = items.filter(function (item) {
      var element = item.element || {};
      var name = element.path || element.path_human || element.title || '';
      return VIDEO_RE.test(name) && !isJunkFile(name);
    });
    if (!items.length) {
      toast('В раздаче нет видеофайлов', 5000);
      clearStage();
      return;
    }

    // Re-parse every file name ourselves instead of trusting only the values
    // Lampa put on the element (which may be 0/0 for an unrecognised name).
    items.forEach(function (item) {
      var element = item.element || {};
      var name = element.path_human || element.path || element.title || '';
      var parsed = parseEpisodePath(name);
      if (!element.season && parsed.season) element.season = parsed.season;
      if (!element.episode && parsed.episode) element.episode = parsed.episode;
      item.__parsed = parsed;
    });

    var context = state.episodeContext;
    if (context) {
      var wantSeason = Number(context.season) || 1;
      var wantEpisode = Number(context.episode) || 1;

      function seasonOf(item) {
        var element = item.element || {};
        var parsed = item.__parsed || {};
        var value = element.season || parsed.season;
        return value === null || value === undefined || value === '' ? null : Number(value);
      }

      function episodeOf(item) {
        var element = item.element || {};
        var parsed = item.__parsed || {};
        var value = element.episode || parsed.episode;
        return value === null || value === undefined || value === '' ? null : Number(value);
      }

      var exact = items.filter(function (item) {
        return seasonOf(item) === wantSeason && episodeOf(item) === wantEpisode;
      });

      if (exact.length) {
        items = exact;
      } else {
        var byEpisode = items.filter(function (item) {
          var season = seasonOf(item);
          return episodeOf(item) === wantEpisode && (season === null || season === wantSeason);
        });

        if (!byEpisode.length) {
          // Continuous numbering across seasons (S05E10 == absolute 98).
          var absolute = absoluteEpisode(context);
          if (absolute) {
            byEpisode = items.filter(function (item) {
              return seasonOf(item) === null && episodeOf(item) === absolute;
            });
          }
        }

        if (byEpisode.length) {
          items = byEpisode;
        } else {
          // Names without episode numbers: fall back to file order inside the
          // right season folder, which is how many old DVD/AVI packs are laid
          // out.  Only do this when nothing in the pack has a number.
          var hasNumbers = items.some(function (item) { return episodeOf(item) !== null; });
          if (!hasNumbers) {
            var ordered = items.slice().sort(function (a, b) {
              return String((a.element || {}).path || '').localeCompare(String((b.element || {}).path || ''));
            });
            var sameSeason = ordered.filter(function (item) {
              var season = seasonOf(item);
              return season === null || season === wantSeason;
            });
            if (sameSeason.length >= wantEpisode) items = [sameSeason[wantEpisode - 1]];
          }
        }
      }
    }

    items.sort(function (a, b) {
      return (parseInt((b.element || {}).length || 0, 10) || 0) - (parseInt((a.element || {}).length || 0, 10) || 0);
    });
    var best = items[0];
    if (!best || !best.item) {
      clearStage();
      return;
    }

    state.currentFile = best.element;
    state.card = best.element.card || state.card;
    if (best.element.season) {
      state.episodeContext = {
        season: best.element.season,
        episode: best.element.episode
      };
    }
    clearStage();
    best.item.trigger('hover:enter');
  }

  // ------------------------------------------------------------------
  // Lampa hooks
  // ------------------------------------------------------------------

  function patchSelect() {
    if (!Lampa.Select || Lampa.Select.__mediaPatched) return;
    var original = Lampa.Select.show;
    Lampa.Select.show = function (options) {
      var result = original.apply(this, arguments);
      try {
        if (
          (state.autoStage === 'menu' || state.autoStage === 'torrents') &&
          state.autoMenuAt &&
          Date.now() - state.autoMenuAt < 8000 &&
          options &&
          options.items &&
          options.items.length
        ) {
          var pick = null;
          var first = options.items[0];
          var firstTitle = String((first && first.title) || '');

          if (first && /смотреть|watch|play/i.test(firstTitle)) {
            // Episode menu: "Смотреть" is the first item.
            pick = first;
          } else if (first && first.btn) {
            // Source menu (TorrServer / Jackett / built-in ...): prefer
            // TorrServer, otherwise take the first source.
            pick = null;
            for (var i = 0; i < options.items.length; i++) {
              var it = options.items[i];
              if (it.btn && /torrserver/i.test(String(it.title || ''))) { pick = it; break; }
            }
            if (!pick) pick = first;
          }

          if (pick) {
            setStage('torrents', 30000);
            state.autoMenuAt = 0;
            setTimeout(function () {
              try {
                if (options.onSelect) options.onSelect(pick);
              } catch (e) {
                console.warn('media: auto select', e);
              }
              try { Lampa.Select.close(); } catch (e) {}
            }, 350);
          }
        }
      } catch (e) {
        console.warn('media: select patch', e);
      }
      return result;
    };
    Lampa.Select.__mediaPatched = true;
  }

  function currentSeason(card) {
    try {
      var active = Lampa.Activity.active();
      if (active && active.season) return Number(active.season);
    } catch (e) {}
    // Never guess "last season" from number_of_seasons: a full card without
    // an explicit season is normally showing season 1.
    return 1;
  }

  function episodeNumber(item) {
    var value = item.find('.season-episode__episode-number').first().text() ||
                item.find('.full-episode__num').first().text();
    var parsed = parseInt(String(value || '').replace(/\D+/g, ''), 10);
    return isNaN(parsed) ? null : parsed;
  }

  function findEpisode(root) {
    var items = root.find('.season-episode').filter(function () {
      return $(this).find('.season-episode__episode-number').length > 0;
    });
    if (!items.length) items = root.find('.full-episode');
    if (!items.length) return null;

    var unwatched = items.filter(function () {
      return $(this).find('.season-episode__viewed, .full-episode--viewed').length === 0;
    });
    return (unwatched.length ? unwatched : items).first();
  }

  function seriesSeasons(card) {
    var seasons = [];
    if (card && card.seasons && card.seasons.length) {
      card.seasons.forEach(function (season) {
        var number = Number(season.season_number);
        if (number > 0) {
          seasons.push({
            number: number,
            count: Number(season.episode_count) || 24
          });
        }
      });
    }
    if (!seasons.length) {
      var total = Number(card && card.number_of_seasons) || 1;
      for (var i = 1; i <= total; i++) seasons.push({ number: i, count: 24 });
    }
    seasons.sort(function (a, b) { return a.number - b.number; });
    return seasons;
  }

  /**
   * Choose the episode one-click playback should open: resume an unfinished
   * episode, otherwise the next one after the most recently watched episode,
   * otherwise S01E01.  Lampa itself has no episode list in the full card, so
   * this is what makes a series card actually play the right episode.
   */
  function resolveSeriesTarget(card) {
    var seasons = seriesSeasons(card);
    if (!seasons.length) return { season: 1, episode: 1 };

    try {
      var active = Lampa.Activity.active();
      // On a plain full card Lampa pre-fills `season` with the *last* season
      // while leaving the episode empty.  That is not a user choice, so only
      // honour the activity when it names a concrete episode as well (for
      // example when playback was started from an episode list).
      var explicitSeason = active && (active.season || active.episode_season);
      var explicitEpisode = active && (active.episode || active.episode_number);
      if (explicitSeason && explicitEpisode) {
        return {
          season: Number(explicitSeason),
          episode: Number(explicitEpisode)
        };
      }
    } catch (e) {}

    var timeline = window.Lampa && Lampa.Timeline;
    var latest = null;
    if (timeline && timeline.watchedEpisode) {
      seasons.forEach(function (season) {
        var count = Math.min(season.count, 60);
        for (var episode = 1; episode <= count; episode++) {
          try {
            var view = timeline.watchedEpisode(card, season.number, episode, true);
            if (view && view.percent > 0) {
              if (!latest || (view.updated || 0) > (latest.updated || 0)) {
                latest = {
                  season: season.number,
                  episode: episode,
                  percent: Number(view.percent) || 0,
                  updated: Number(view.updated) || 0
                };
              }
            }
          } catch (e) {}
        }
      });
    }

    if (!latest) return { season: seasons[0].number, episode: 1 };
    if (latest.percent < 85) {
      return { season: latest.season, episode: latest.episode };
    }

    for (var i = 0; i < seasons.length; i++) {
      if (seasons[i].number === latest.season) {
        if (latest.episode < seasons[i].count) {
          return { season: latest.season, episode: latest.episode + 1 };
        }
        if (seasons[i + 1]) return { season: seasons[i + 1].number, episode: 1 };
      }
    }
    return { season: latest.season, episode: latest.episode };
  }

  function cancelCardAutostart() {
    state.autoStartCanceled = true;
    state.autoMenuAt = 0;
    if (state.autoStage === 'menu' || state.autoStage === 'torrents') {
      state.autoStage = null;
    }
  }

  function startSeries(root, card) {
    state.episodeContext = resolveSeriesTarget(card);
    var started = Date.now();
    (function wait() {
      if (activeComponent() !== 'full') return;
      var button = root.find('.full-start-new__buttons .button--play');
      if (!button.length) button = $('.full-start-new__buttons .button--play');
      if (button.length) {
        // The button can be in the DOM a moment before the full component
        // binds its hover:enter handler.  Give it time, then click once.
        setTimeout(function () {
          if (activeComponent() !== 'full') return;
          // The user opened the per-series autoplay dialog on the card; do
          // not hijack the screen by starting playback underneath it.
          if (state.titleAutoplayOpen || state.autoStartCanceled) return;
          setStage('menu', 15000);
          state.autoMenuAt = Date.now();
          button.trigger('hover:enter');
        }, 800);
        return;
      }
      if (Date.now() - started < 10000) setTimeout(wait, 300);
    })();
  }

  function startMovie(root) {
    setTimeout(function () {
      if (activeComponent() !== 'full') return;
      if (state.titleAutoplayOpen || state.autoStartCanceled) return;
      var button = root.find('.full-start-new__buttons .button--play');
      if (!button.length) button = $('.full-start-new__buttons .button--play');
      if (!button.length) return;
      setStage('torrents', 30000);
      state.autoMenuAt = Date.now();
      button.trigger('hover:enter');
    }, 900);
  }

  function bind() {
    patchController();
    patchSelect();
    patchParser();
    installTorrentSourceSwitch();
    patchTorserverParse();
    enableTranscoding();
    bindLocalFullCard();

    Lampa.Listener.follow('full', function (event) {
      if (!event || event.type !== 'complite') return;
      var card = event.data && event.data.movie;
      if (!card) return;
      // Local library cards are enriched online but still play from disk.
      // Do not start the online torrent parser for them: that was what made
      // the card hang.
      if (card._local) return;
      // A new card starts without a selected release.  Without this reset the
      // previous card's torrent would bias both auto-pick and tracker-aware
      // pack selection.
      var previousFull = state.fullCard;
      var fullActivity = '';
      try { fullActivity = String((Lampa.Activity.active() || {}).id || ''); } catch (e) {}
      var differentCard = !previousFull ||
          String(previousFull.id) !== String(card.id) ||
          String(previousFull.source || '') !== String(card.source || '');
      if (differentCard) {
        state.currentTorrent = null;
        state.currentFile = null;
        state.preferredTorrent = null;
        state.preferredTracker = '';
        state.preferredSource = '';
        state.autoPickAt = 0;
        state.autoPickElement = null;
      } else if (state.fullActivityId !== fullActivity) {
        // The same show was opened again (for example after leaving the
        // player).  The old torrent is stale, but the tracker the user was
        // browsing must survive so a whole-series download does not jump to
        // another indexer.
        state.currentTorrent = null;
        state.currentFile = null;
      }
      state.fullActivityId = fullActivity;
      // Keep the full component card separate: torrent/file elements often
      // carry a trimmed card that would otherwise erase seasons and
      // original_language needed by the whole-series search.
      state.fullCard = card;
      state.card = card;
      state.episodeContext = null;
      state.autoStartCanceled = false;
      state.torrentItems = [];
      state.fileItems = [];

      var body = event.body || $(document);
      localMatchWait(body, function (found) {
        // A local copy is offered as a separate button; keep the card open
        // instead of immediately running the torrent source menu.
        if (found) return;
        ensureAutoplayPrefs(function () {
          if (isSeries(card)) {
            if (seriesAutoplayEnabled(card)) startSeries(body, card);
          } else {
            startMovie(body);
          }
        });
      });
    });

    Lampa.Listener.follow('torrent', function (event) {
      if (!event) return;
      if (event.type === 'render') {
        state.torrentItems.push(event);
        // If the torrent list opens directly (no "Смотреть" menu), the
        // stage may still be "menu"; treat it as torrents as well.
        if (state.autoStage === 'menu' || state.autoStage === 'torrents') {
          setStage('torrents', 30000);
          clearTimeout(state.torrentTimer);
          state.torrentTimer = setTimeout(pickTorrent, 1100);
        }
      } else if (event.type === 'onenter') {
        var autoPick = state.autoPickElement
          ? event.element === state.autoPickElement
          : Boolean(state.autoPickAt && Date.now() - state.autoPickAt < 2000);
        state.autoPickAt = 0;
        state.autoPickElement = null;
        if (!autoPick) {
          // A manual pick must cancel the pending auto-pick: otherwise a
          // higher-seeded release can overwrite the one the user chose a
          // moment later and the download would follow the wrong tracker.
          clearTimeout(state.torrentTimer);
          state.torrentTimer = null;
          if (state.autoStage === 'torrents' || state.autoStage === 'menu') state.autoStage = null;
        }
        state.currentTorrent = event.element;
        state.preferredTorrent = event.element;
        state.preferredTracker = String(event.element.Tracker || '').trim();
        state.preferredSource = torrentSource(event.element);
        state.card = event.element.card || state.card;
        if (window.Lampa.Player && Lampa.Player.opened && Lampa.Player.opened()) {
          setTimeout(addPlayerUi, 200);
        }
      }
    });

    Lampa.Listener.follow('torrent_file', function (event) {
      if (!event) return;
      if (event.type === 'render') {
        state.fileItems.push(event);
        if (state.autoStage === 'files') {
          clearTimeout(state.fileTimer);
          state.fileTimer = setTimeout(pickFile, 900);
        }
      } else if (event.type === 'onenter') {
        state.currentFile = event.element;
        if (event.params && event.params.movie) state.card = event.params.movie;
        if (event.element) state.currentTorrent = state.currentTorrent || null;
      }
    });

    Lampa.Player.listener.follow('start', function (data) {
      state.uiRetries = 0;
      bindSoundUnlock();
      setTimeout(function () {
        addPlayerUi();
        ensureSound();
      }, 500);
      setTimeout(ensureSound, 2000);
      // A playlist row keeps its resolved URL, so Lampa can start it again
      // without calling prepareLocalPlaylistItem.  Sync the audio/subtitle
      // context when the user navigates back to such an episode.
      if (data && data._localSource) {
        var source = data._localSource;
        if (localPlayback.kind !== source.kind || localPlayback.rel !== source.rel) {
          applyLocalPlaybackSource(source);
          var media = {
            card: data.card,
            title: data.title || data.fname || '',
            fname: data.fname || data.title || ''
          };
          localPlayback.subtitleKey = localSubtitleMemoryKey(source.kind, media, source);
          localPlayback.subtitleSession++;
          var session = localPlayback.subtitleSession;
          localStartSubtitleMonitor(session);
          localAutoSelectSubtitle(localPlayback.subtitles);
          warmLocalSubtitles(source.kind, source.rel, source.token, source.embedded || []);
        }
      }
    });
    try { Lampa.PlayerVideo.listener.follow('pause', localRememberSubtitleChoice); } catch (e) {}
    Lampa.Player.listener.follow('destroy', removePlayerUi);
    Lampa.Player.listener.follow('destroy', function () {
      localRememberSubtitleChoice();
      // A torrent or another player can be opened later; do not let its
      // subtitle choice be written under the last local title.
      localPlayback.localActive = false;
    });
  }

  // ------------------------------------------------------------------
  // picture-in-picture / mini player
  //
  // Lampa's PiP button used to call requestPictureInPicture() and leave the
  // full-screen player layer on top of everything, so the catalog could not
  // be used.  The bridge below keeps the video alive, hides (or shrinks) the
  // player layer, and lets the content screen take over.  When native PiP is
  // unavailable, the same button shrinks the player into a small in-page
  // window, so the feature still works in a browser/WebView without PiP.
  // ------------------------------------------------------------------

  var pipState = {
    minimized: false,
    native: false,
    el: null,
    video: null,
    overlay: null,
    bodyViewing: false,
    onLeave: null,
    onEnter: null,
    onClick: null
  };

  function pipVideo() {
    try {
      return (window.Lampa && Lampa.PlayerVideo && Lampa.PlayerVideo.video()) || null;
    } catch (e) {
      return null;
    }
  }

  function pipNativeActive() {
    var video = pipVideo();
    return Boolean(video && document.pictureInPictureElement &&
      document.pictureInPictureElement === video);
  }

  function pipSupported(video) {
    return Boolean(video && document.pictureInPictureEnabled &&
      typeof video.requestPictureInPicture === 'function');
  }

  function installPipStyles() {
    if (document.getElementById('media-pip-style')) return;
    var style = document.createElement('style');
    style.id = 'media-pip-style';
    style.textContent = [
      '.media-pip-frame { position: fixed !important; right: 1.6em !important; bottom: 1.6em !important; left: auto !important; top: auto !important; width: 26em !important; height: 14.6em !important; background: #000 !important; z-index: 9999 !important; overflow: hidden !important; border-radius: .6em !important; box-shadow: 0 0 2.4em rgba(0,0,0,.85) !important; opacity: 1 !important; pointer-events: auto !important; }',
      '@media (max-width: 800px) { .media-pip-frame { width: 18em !important; height: 10.1em !important; right: .8em !important; bottom: .8em !important; } }',
      '.media-pip-frame.media-pip-native { opacity: 0 !important; pointer-events: none !important; z-index: -1 !important; }',
      '.media-pip-frame > * { display: none !important; }',
      '.media-pip-frame > .player-video { display: block !important; position: absolute !important; inset: 0 !important; width: 100% !important; height: 100% !important; }',
      '.media-pip-frame .player-video__display { position: absolute !important; inset: 0 !important; width: 100% !important; height: 100% !important; }',
      '.media-pip-frame .player-video__video { position: absolute !important; inset: 0 !important; width: 100% !important; height: 100% !important; object-fit: contain !important; }',
      '.media-pip-frame .player-video__overlay, .media-pip-frame .player-video__subtitles, .media-pip-frame .player-video__paused, .media-pip-frame .player-video__loader { display: none !important; }',
      '.media-pip-frame .media-pip-restore { display: block !important; position: absolute !important; top: .6em !important; right: .6em !important; z-index: 3 !important; padding: .35em .8em !important; border-radius: 1em !important; background: rgba(0,0,0,.7) !important; color: #fff !important; font-size: 1.1em !important; line-height: 1.2 !important; cursor: pointer !important; pointer-events: auto !important; }',
      '.media-pip-overlay { position: fixed !important; left: 1.6em !important; bottom: 1.6em !important; z-index: 10000 !important; display: flex !important; align-items: center !important; gap: .8em !important; max-width: min(34em, 44vw) !important; padding: .7em .9em !important; border-radius: .8em !important; background: rgba(12,14,18,.94) !important; color: #fff !important; box-shadow: 0 .6em 2.4em rgba(0,0,0,.55) !important; cursor: pointer !important; pointer-events: auto !important; }',
      '.media-pip-overlay.focus { box-shadow: 0 0 0 .15em #fff, 0 .6em 2.4em rgba(0,0,0,.55) !important; }',
      '.media-pip-overlay__poster { width: 3.4em !important; height: 5em !important; flex-shrink: 0 !important; border-radius: .4em !important; overflow: hidden !important; background: #262829 !important; }',
      '.media-pip-overlay__poster img { width: 100% !important; height: 100% !important; object-fit: cover !important; display: block !important; }',
      '.media-pip-overlay__body { min-width: 0 !important; flex: 1 1 auto !important; }',
      '.media-pip-overlay__label { font-size: .95em !important; opacity: .55 !important; letter-spacing: .06em !important; text-transform: uppercase !important; margin-bottom: .15em !important; }',
      '.media-pip-overlay__title { font-size: 1.35em !important; font-weight: 600 !important; line-height: 1.2 !important; overflow: hidden !important; text-overflow: ellipsis !important; white-space: nowrap !important; }',
      '.media-pip-overlay__sub { font-size: 1.05em !important; opacity: .7 !important; line-height: 1.25 !important; margin-top: .15em !important; overflow: hidden !important; text-overflow: ellipsis !important; white-space: nowrap !important; }',
      '.media-pip-overlay__action { flex-shrink: 0 !important; padding: .55em 1em !important; border-radius: 2em !important; background: #fff !important; color: #000 !important; font-size: 1.1em !important; font-weight: 600 !important; white-space: nowrap !important; }',
      '@media (max-width: 800px) { .media-pip-overlay { left: .8em !important; bottom: .8em !important; max-width: 56vw !important; padding: .55em .7em !important; } .media-pip-overlay__poster { width: 2.6em !important; height: 3.8em !important; } .media-pip-overlay__action { padding: .45em .75em !important; } }'
    ].join('\n');
    (document.head || document.documentElement).appendChild(style);
  }

  function pipUnbindVideo() {
    var video = pipState.video;
    if (!video) return;
    try {
      if (pipState.onLeave) video.removeEventListener('leavepictureinpicture', pipState.onLeave);
      if (pipState.onEnter) video.removeEventListener('enterpictureinpicture', pipState.onEnter);
      if (pipState.onClick) video.removeEventListener('click', pipState.onClick);
    } catch (e) {}
    pipState.onLeave = null;
    pipState.onEnter = null;
    pipState.onClick = null;
    pipState.video = null;
  }

  function pipBindVideo(video) {
    if (!video || pipState.video === video) return;
    pipUnbindVideo();
    pipState.video = video;
    pipState.onLeave = function () {
      if (!pipState.minimized || !pipState.native) return;
      // Native PiP ended (Esc, the OS close button, or the end of the video).
      // Keep the film alive in the in-page mini window instead of jumping
      // back to full screen: the user is browsing the catalog and Back must
      // keep navigating.
      pipState.native = false;
      var el = pipState.el;
      if (el && window.jQuery) {
        var frame = $(el);
        frame.removeClass('media-pip-native');
        pipRestoreBadge(el);
      }
    };
    pipState.onEnter = function () {
      if (pipState.minimized && !pipState.native) {
        pipState.native = true;
        var el = pipState.el;
        if (el && window.jQuery) $(el).addClass('media-pip-native');
      }
    };
    pipState.onClick = function () {
      if (pipState.minimized && !pipState.native) restorePipPlayer();
    };
    try {
      video.addEventListener('leavepictureinpicture', pipState.onLeave);
      video.addEventListener('enterpictureinpicture', pipState.onEnter);
      video.addEventListener('click', pipState.onClick);
    } catch (e) {}
  }

  function pipRestoreBadge(el) {
    if (!el || !window.jQuery) return;
    var frame = $(el);
    if (!frame || !frame.length) return;
    if (!frame.find('.media-pip-restore').length) {
      var badge = $('<div class="media-pip-restore">Развернуть</div>');
      badge.on('click', function (event) {
        if (event) {
          event.preventDefault();
          event.stopPropagation();
        }
        restorePipPlayer();
      });
      frame.append(badge);
    }
  }

  function minimizePipLayer(native) {
    var el = $('.player')[0] || $('.media-pip-frame')[0];
    if (!el) {
      toast('Не удалось свернуть плеер', 3000);
      return;
    }
    var video = pipVideo();
    pipState.minimized = true;
    pipState.native = Boolean(native);
    pipState.el = el;
    pipState.bodyViewing = $('body').hasClass('player--viewing');
    pipBindVideo(video);
    if (window.jQuery) {
      var frame = $(el);
      frame.removeClass('player').addClass('media-pip-frame');
      if (native) frame.addClass('media-pip-native');
    }
    if (!native) pipRestoreBadge(el);
    $('body').removeClass('player--viewing').addClass('media-pip-minimized');
    pipOverlayShow();
    // Lampa's toContent() closes the player when it sees .player.  The class
    // is already gone, but guard Player.close for the duration of the switch
    // so a modal or a race cannot destroy the video.
    var close = null;
    try {
      close = Lampa.Player && Lampa.Player.close;
      if (close) Lampa.Player.close = function () {};
    } catch (e) {}
    try {
      if (window.Lampa && Lampa.Controller) Lampa.Controller.toggle('content');
    } catch (e) {}
    try {
      if (close) Lampa.Player.close = close;
    } catch (e) {}
    toast(native
      ? 'Свернули в PiP. Фильм продолжает играть.'
      : 'Свернули в окно. Фильм продолжает играть.', 3500);
  }

  function restorePipPlayer() {
    if (!pipState.minimized) return;
    var el = pipState.el || $('.media-pip-frame')[0];
    var wasNative = pipState.native;
    pipState.minimized = false;
    pipState.native = false;
    pipUnbindVideo();
    if (window.jQuery && el) {
      var frame = $(el);
      frame.find('.media-pip-restore').remove();
      frame.removeClass('media-pip-frame media-pip-native').addClass('player');
    }
    $('body').removeClass('media-pip-minimized');
    pipOverlayHide();
    if (pipState.bodyViewing) $('body').addClass('player--viewing');
    pipState.bodyViewing = false;
    if (wasNative) {
      try {
        if (document.pictureInPictureElement) document.exitPictureInPicture();
      } catch (e) {}
    }
    try {
      if (window.Lampa && Lampa.Controller) Lampa.Controller.toggle('player');
    } catch (e) {}
    try {
      if (window.Lampa && Lampa.PlayerPanel && Lampa.PlayerPanel.hide) Lampa.PlayerPanel.hide();
    } catch (e) {}
  }

  function resetPipForPlayback() {
    if (!pipState.minimized) return;
    var wasNative = pipState.native;
    pipState.minimized = false;
    pipState.native = false;
    pipUnbindVideo();
    var el = pipState.el;
    if (window.jQuery && el) {
      var frame = $(el);
      frame.find('.media-pip-restore').remove();
      frame.removeClass('media-pip-frame media-pip-native').addClass('player');
    }
    $('body').removeClass('media-pip-minimized');
    pipOverlayHide();
    if (wasNative) {
      try {
        if (document.pictureInPictureElement) document.exitPictureInPicture();
      } catch (e) {}
    }
  }

  function togglePipMinimize() {
    if (pipState.minimized) {
      restorePipPlayer();
      return;
    }
    var video = pipVideo();
    if (!video) {
      toast('Видео ещё не готово', 3000);
      return;
    }
    if (pipNativeActive()) {
      minimizePipLayer(true);
      return;
    }
    if (pipSupported(video)) {
      try {
        var request = video.requestPictureInPicture();
        if (request && typeof request.then === 'function') {
          request.then(function () {
            minimizePipLayer(true);
          }, function () {
            minimizePipLayer(false);
          });
        } else {
          setTimeout(function () {
            minimizePipLayer(pipNativeActive());
          }, 150);
        }
      } catch (e) {
        minimizePipLayer(false);
      }
    } else {
      minimizePipLayer(false);
    }
  }

  function pipShowButton() {
    try {
      var panel = Lampa.PlayerPanel && Lampa.PlayerPanel.render && Lampa.PlayerPanel.render();
      if (!panel || !panel.length) return;
      var button = panel.find('.player-panel__pip');
      if (button && button.length) button.removeClass('hide');
    } catch (e) {}
  }

  function pipOverlayData() {
    var data = {};
    try { data = (Lampa.Player.playdata && Lampa.Player.playdata()) || {}; } catch (e) {}
    var card = data.card || {};
    var series = Boolean(data.season || data.episode);
    var title = card.title || card.name || data.title || 'Сейчас играет';
    var sub = '';
    if (series) {
      sub = 'Сезон ' + (Number(data.season) || 1) + ' · Серия ' + (Number(data.episode) || 1);
      var episode = data.fname || data.title || '';
      if (episode && episode !== title) sub += ' · ' + episode;
    } else {
      sub = 'Фильм';
    }
    var img = data.img || card.img || '';
    if (!img && card.poster_path) {
      try { img = Lampa.Api.img(card.poster_path, 'w300'); } catch (e) {}
    }
    return { title: title, sub: sub, img: img };
  }

  function pipOverlayHide() {
    if (pipState.overlay) {
      try { pipState.overlay.remove(); } catch (e) {}
      pipState.overlay = null;
    }
  }

  function pipOverlayShow() {
    if (!pipState.minimized || !window.jQuery) return;
    var info = pipOverlayData();
    var overlay = $(
      '<div class="media-pip-overlay selector">' +
        '<div class="media-pip-overlay__poster"></div>' +
        '<div class="media-pip-overlay__body">' +
          '<div class="media-pip-overlay__label">Сейчас играет</div>' +
          '<div class="media-pip-overlay__title"></div>' +
          '<div class="media-pip-overlay__sub"></div>' +
        '</div>' +
        '<div class="media-pip-overlay__action">Продолжить</div>' +
      '</div>'
    );
    overlay.find('.media-pip-overlay__title').text(info.title);
    overlay.find('.media-pip-overlay__sub').text(info.sub);
    if (info.img) {
      var img = $('<img />');
      img.attr('src', info.img);
      img.attr('alt', '');
      overlay.find('.media-pip-overlay__poster').append(img);
    } else {
      overlay.find('.media-pip-overlay__poster').css('display', 'none');
    }
    overlay.on('hover:enter', function () { restorePipPlayer(); });
    pipOverlayHide();
    pipState.overlay = overlay;
    $('body').append(overlay);
    pipOverlayAttach();
  }

  function pipOverlayAttach() {
    if (!pipState.minimized || !pipState.overlay || !window.Lampa || !Lampa.Controller) return;
    var el = pipState.overlay[0];
    if (!el || el.__mediaPipAttached) return;
    try {
      if (Lampa.Controller.enabled && Lampa.Controller.enabled().name === 'content') {
        Lampa.Controller.collectionAppend(el);
        el.__mediaPipAttached = true;
      }
    } catch (e) {}
  }

  function pipOverlayResetAttach() {
    if (!pipState.overlay) return;
    var el = pipState.overlay[0];
    if (el) el.__mediaPipAttached = false;
    setTimeout(pipOverlayAttach, 200);
  }

  function installPipBridge() {
    if (!window.Lampa || !Lampa.PlayerVideo) return;
    installPipStyles();
    if (!Lampa.PlayerVideo.__mediaPipBridge) {
      Lampa.PlayerVideo.__mediaPipBridge = true;
      // PlayerPanel's PiP button calls PlayerVideo.pip(); replacing the
      // method keeps the button working without touching its DOM handler.
      Lampa.PlayerVideo.pip = togglePipMinimize;
    }
    // Make the button available on every platform: even where native PiP is
    // missing, the in-page mini window still works.
    pipShowButton();
    if (Lampa.Player && Lampa.Player.listener && !Lampa.Player.listener.__mediaPipPlayback) {
      Lampa.Player.listener.__mediaPipPlayback = true;
      Lampa.Player.listener.follow('start', function () {
        resetPipForPlayback();
        pipShowButton();
      });
      Lampa.Player.listener.follow('destroy', resetPipForPlayback);
    }
    if (Lampa.Listener && !Lampa.Listener.__mediaPipActivity) {
      Lampa.Listener.__mediaPipActivity = true;
      Lampa.Listener.follow('activity', function () {
        if (!pipState.minimized) return;
        pipOverlayShow();
      });
    }
    if (Lampa.Controller && Lampa.Controller.listener && !Lampa.Controller.listener.__mediaPipToggle) {
      Lampa.Controller.listener.__mediaPipToggle = true;
      Lampa.Controller.listener.follow('toggle', function (e) {
        if (!pipState.minimized || !e || e.name !== 'content') return;
        pipOverlayResetAttach();
      });
    }
  }

  function init() {
    if (!window.Lampa || !Lampa.Listener || !Lampa.Player) {
      setTimeout(init, 250);
      return;
    }
    window.__mediaHelperState = state;
    installHlsTuning();
    installPlayerErrorFilter();
    installEntryStatusHooks();
    installLocalHistory();
    installLocalProgress();
    installPipBridge();
    window.__mediaHelper = {
      addPlayerUi: addPlayerUi,
      removePlayerUi: removePlayerUi,
      ensureSound: ensureSound,
      requestDownload: requestDownload,
      showCardDownloadMenu: showCardDownloadMenu,
      addFullDownloadButton: addFullDownloadButton,
      findMovieDownloadRelease: findMovieDownloadRelease,
      parseEpisodeName: parseEpisodeName,
      parseEpisodePath: parseEpisodePath,
      torrentPackInfo: torrentPackInfo,
      exactTitleMatch: exactTitleMatch,
      looksEpisodic: looksEpisodic,
      relevanceScore: relevanceScore,
      scoreTorrent: scoreTorrent,
      pickTorrent: pickTorrent,
      pickFile: pickFile,
      resolveSeriesTarget: resolveSeriesTarget,
      totalSeasons: totalSeasons,
      seasonRanges: seasonRanges,
      seriesPackQueries: seriesPackQueries,
      seriesPackCandidate: seriesPackCandidate,
      buildSeriesPlan: buildSeriesPlan,
      buildSeasonPlan: buildSeasonPlan,
      currentTrackerPool: currentTrackerPool,
      collectSeriesPacks: collectSeriesPacks,
      releaseLanguageMap: releaseLanguageMap,
      releaseLanguageKeys: releaseLanguageKeys,
      releaseAudioMatches: releaseAudioMatches,
      audioPreferenceScore: audioPreferenceScore,
      autoplayPrefsFor: autoplayPrefsFor,
      localAudioTitle: localAudioTitle,
      pickLocalAudio: pickLocalAudio,
      localPickSubtitle: localPickSubtitle,
      buildLocalVoiceovers: buildLocalVoiceovers,
      openAutoplaySettings: openAutoplaySettings,
      openTitleAutoplaySettings: openTitleAutoplaySettings,
      state: state
    };
    bind();
    installDownloads();
    console.log('media: helper loaded');
  }

  init();
})();
