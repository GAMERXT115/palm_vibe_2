import 'dart:js_interop';

@JS('eval')
external JSAny? _jsEval(String code);

void applyWebAudioBoost(int percent) {
  final gain = percent <= 100 ? 1.0 : (percent / 100.0).clamp(1.0, 10.0);
  _jsEval('''
    (function() {
      const videos = document.querySelectorAll('video');
      if (!videos.length) return;
      window._pvAudioCtx = window._pvAudioCtx || new (window.AudioContext || window.webkitAudioContext)();
      if (window._pvAudioCtx.state === 'suspended') window._pvAudioCtx.resume();
      videos.forEach(v => {
        if (!v._pvGain) {
          try {
            v.crossOrigin = 'anonymous';
            const src = window._pvAudioCtx.createMediaElementSource(v);
            const g = window._pvAudioCtx.createGain();
            src.connect(g);
            g.connect(window._pvAudioCtx.destination);
            v._pvGain = g;
          } catch (_) {}
        }
        if (v._pvGain) v._pvGain.gain.value = $gain;
      });
    })();
  ''');
}
