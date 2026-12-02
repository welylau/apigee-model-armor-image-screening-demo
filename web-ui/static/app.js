/* Model Armor Image Screening: single-page UI. Vanilla JS, no innerHTML. */
(function () {
  'use strict';

  var state = { scenarios: [], selected: null, upload: null, running: false, maxBytes: 4 * 1024 * 1024 };
  var $ = function (id) { return document.getElementById(id); };

  function el(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) { n.className = cls; }
    if (text !== undefined) { n.textContent = text; }
    return n;
  }

  // ---------------------------------------------------------------- samples
  function renderSamples() {
    var box = $('samples');
    box.replaceChildren();
    state.scenarios.forEach(function (s) {
      var b = el('button', 'sample');
      b.type = 'button';
      b.setAttribute('data-scenario', s.id);
      b.setAttribute('aria-pressed', 'false');
      if (s.description) { b.title = s.description; }
      var img = el('img', 'sample-thumb');
      img.src = s.image;
      img.alt = '';
      b.appendChild(img);
      b.appendChild(el('span', 'sample-label', s.label));
      b.appendChild(el('span', 'sample-tag tag-' + s.expect, s.expect === 'allowed' ? 'expect: allowed' : 'expect: blocked'));
      b.addEventListener('click', function () { selectScenario(s.id); });
      box.appendChild(b);
    });

    // Upload your own
    var up = el('button', 'sample');
    up.type = 'button';
    up.setAttribute('data-scenario', 'upload');
    up.setAttribute('aria-pressed', 'false');
    up.appendChild(el('span', 'sample-thumb sample-thumb-upload', '⤒'));
    up.appendChild(el('span', 'sample-label', 'Upload your own'));
    up.appendChild(el('span', 'sample-tag tag-upload', 'PNG / JPEG, max 4 MB'));
    var input = el('input', 'is-hidden');
    input.type = 'file';
    input.accept = 'image/png,image/jpeg';
    up.addEventListener('click', function () { input.click(); });
    input.addEventListener('change', function () { if (input.files && input.files[0]) { readUpload(input.files[0]); } input.value = ''; });
    box.appendChild(up);
    box.appendChild(input);
  }

  function markPressed(id) {
    document.querySelectorAll('[data-scenario]').forEach(function (b) {
      b.setAttribute('aria-pressed', b.getAttribute('data-scenario') === id ? 'true' : 'false');
    });
  }

  function showPreview(src, name) {
    var img = $('previewImg');
    img.src = src;
    img.classList.remove('is-hidden');
    $('previewEmpty').classList.add('is-hidden');
    $('previewName').textContent = name;
    $('runBtn').disabled = false;
    resetResult();
  }

  function selectScenario(id) {
    var s = state.scenarios.find(function (x) { return x.id === id; });
    if (!s) { return; }
    state.selected = s.id;
    state.upload = null;
    markPressed(s.id);
    showPreview(s.image, s.image.split('/').pop() + (s.description ? ' · ' + s.description : ''));
  }

  function readUpload(file) {
    if (!/^image\/(png|jpeg)$/.test(file.type)) { return showError('Only PNG or JPEG images are supported.'); }
    if (file.size > state.maxBytes) { return showError('Image must be 4 MB or smaller.'); }
    var reader = new FileReader();
    reader.onload = function () {
      var url = String(reader.result || '');
      state.upload = url.slice(url.indexOf(',') + 1);
      state.selected = 'upload';
      markPressed('upload');
      showPreview(url, file.name + ' · ' + Math.round(file.size / 1024) + ' KB');
    };
    reader.onerror = function () { showError('Could not read the file.'); };
    reader.readAsDataURL(file);
  }

  // ---------------------------------------------------------------- result
  function setVerdict(kind, label, reason) {
    $('verdict').className = 'verdict verdict-' + kind;
    $('verdictLabel').textContent = label;
    $('verdictReason').textContent = reason;
  }

  function resetResult() {
    setVerdict('idle', 'Ready', 'Press Screen image.');
    ['mArmor', 'mTotal', 'mHttp'].forEach(function (id) { $(id).textContent = '–'; });
    $('answerText').textContent = '–';
    $('rawRequest').textContent = '–';
    $('rawResult').textContent = '–';
  }

  function showError(msg) {
    setVerdict('error', 'Error', msg);
  }

  function ms(v) { return (v === null || v === undefined || v === '') ? '–' : Number(v).toLocaleString() + ' ms'; }

  function render(r) {
    $('mArmor').textContent = ms(r.armorLatencyMs);
    $('mTotal').textContent = ms(r.latencyMs);
    $('mHttp').textContent = String(r.httpStatus || '–');
    $('rawRequest').textContent = r.armorRequest ? JSON.stringify(r.armorRequest, null, 2) : '–';
    $('rawResult').textContent = r.armorResult ? JSON.stringify(r.armorResult, null, 2) : '(no Model Armor result)';

    if (r.verdict === 'allowed') {
      setVerdict('allowed', '✓ Allowed', 'Model Armor found nothing, so Apigee sent the image to Gemini.');
      $('answerText').textContent = r.answer || '–';
    } else if (r.verdict === 'blocked') {
      setVerdict('blocked', '✕ Blocked', r.reason || r.message || 'Blocked by Model Armor.');
      $('answerText').textContent = 'Not called. The image never reached the model.';
    } else {
      setVerdict('error', 'Not screened', (r.message || r.error || 'Request failed') + ' Nothing was sent to the model.');
      $('answerText').textContent = 'Not called.';
    }
  }

  function run() {
    if (state.running || !state.selected) { return; }
    state.running = true;
    $('runBtn').disabled = true;
    $('runBtn').textContent = 'Screening…';
    setVerdict('running', 'Screening…', 'Apigee is asking Model Armor about this image.');

    var body = state.selected === 'upload'
      ? { scenarioId: 'upload', imageBase64: state.upload }
      : { scenarioId: state.selected };

    fetch('/api/screen', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) })
      .then(function (res) { return res.json().then(function (j) { return { status: res.status, json: j }; }); })
      .then(function (r) {
        if (r.status !== 200) { render({ verdict: 'error', message: r.json.error || ('HTTP ' + r.status), httpStatus: r.status }); return; }
        render(r.json);
      })
      .catch(function () { render({ verdict: 'error', message: 'The demo server did not answer.' }); })
      .finally(function () {
        state.running = false;
        $('runBtn').disabled = false;
        $('runBtn').textContent = 'Screen image';
      });
  }

  // ---------------------------------------------------------------- config
  function loadConfig() {
    return fetch('/api/config')
      .then(function (r) { if (!r.ok) { throw new Error('config'); } return r.json(); })
      .then(function (cfg) {
        state.scenarios = cfg.scenarios || [];
        state.maxBytes = cfg.maxImageBytes || state.maxBytes;
      })
      .catch(function () { showError('The demo server did not answer.'); });
  }

  document.addEventListener('DOMContentLoaded', function () {
    $('runBtn').addEventListener('click', run);
    loadConfig().then(function () {
      renderSamples();
      selectScenario(state.scenarios[0] && state.scenarios[0].id);
    });
  });
})();
