// Spyglass 3D model preview (.gltf, .glb). ModelRenderer.swift injects the
// payload as `window.spyglassPayload` before this file runs:
//
//   { mode: "model", modelURL, thumbnail }
//
// `modelURL` is on the host's spyglass-model: scheme, which serves the model
// and the buffers and images it references. `THREE` is the three.js bundle
// that scripts/vendor-web.sh builds; it exports only the names used here.
//
// The host shows the preview once the page's load event fires, so three.js
// and the GPU are set up only after that. Frames are drawn only when
// something changes: the camera moves, the view resizes, or an animation
// is playing.
//
// With `thumbnail` set, the page is a still for Finder: the background is
// transparent, nothing animates, and `data-rendered` on the root element
// says when the snapshot can be taken ("1" once the model is drawn,
// "failed" when it can't be).
(function () {
  'use strict';

  const payload = window.spyglassPayload || {};
  const thumbnail = payload.thumbnail === true;
  const root = document.documentElement;
  if (thumbnail) {
    root.style.background = 'transparent';
    document.body.style.background = 'transparent';
  }

  // Where the camera starts, as a direction from the model's centre: in
  // front, a little to the right and above.
  const VIEW_DIRECTION = [0.45, 0.4, 0.8];
  // Room around the framed model: the camera stands this much farther back
  // than the closest distance at which its bounding box fits the view.
  const FRAME_MARGIN = 1.2;
  // Device pixels per CSS pixel at most, which keeps a large Retina window light.
  const MAX_PIXEL_RATIO = 2;
  const CANT_SHOW = "Can't show this model";

  const view = element('div', 'model-view');
  const status = element('div', 'model-status');
  view.append(status);
  document.body.append(view);

  function element(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function showLoading(text) {
    status.className = 'model-status loading';
    status.textContent = text;
  }

  function showMessage(title, detail) {
    if (thumbnail) root.dataset.rendered = 'failed';
    status.className = 'model-status';
    status.textContent = '';
    status.append(element('div', 'model-status-title', title));
    if (detail) status.append(element('div', 'model-status-detail', detail));
  }

  if (!payload.modelURL) {
    showMessage(CANT_SHOW);
    return;
  }
  showLoading('Loading model…');
  if (document.readyState === 'complete') loadThree();
  else window.addEventListener('load', loadThree, { once: true });

  function loadThree() {
    const script = document.createElement('script');
    script.src = 'vendor/three/three.min.js';
    script.onload = start;
    script.onerror = () => showMessage(CANT_SHOW);
    document.head.append(script);
  }

  function start() {
    let renderer;
    try {
      // A thumbnail is read back after drawing, so its buffer has to stay.
      renderer = new THREE.WebGLRenderer({ antialias: true, alpha: true, preserveDrawingBuffer: thumbnail });
    } catch (error) {
      console.error(error);
      showMessage(CANT_SHOW, "3D graphics aren't available.");
      return;
    }
    const canvas = renderer.domElement;
    renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, MAX_PIXEL_RATIO));
    // Transparent, so the page background follows the light or dark theme.
    renderer.setClearColor(0x000000, 0);
    renderer.toneMapping = THREE.NeutralToneMapping;
    view.prepend(canvas);

    const scene = new THREE.Scene();
    // Even studio light from a room generated on the spot, which PBR
    // materials need to look right; nothing is downloaded.
    const environment = new THREE.PMREMGenerator(renderer);
    scene.environment = environment.fromScene(new THREE.RoomEnvironment(), 0.04).texture;
    environment.dispose();

    const camera = new THREE.PerspectiveCamera(40, 1, 0.01, 100);
    camera.position.set(0, 0, 1);
    const controls = new THREE.OrbitControls(camera, canvas);
    controls.enableDamping = true;
    controls.addEventListener('change', requestFrame);

    const timer = new THREE.Timer();
    timer.connect(document);
    let mixer = null;
    let frameRequested = false;

    function requestFrame() {
      if (frameRequested) return;
      frameRequested = true;
      requestAnimationFrame(drawFrame);
    }

    function drawFrame(time) {
      frameRequested = false;
      timer.update(time);
      if (mixer) mixer.update(Math.min(timer.getDelta(), 0.1));
      // Damping keeps the camera gliding for a moment after the pointer stops.
      const moving = controls.update();
      renderer.render(scene, camera);
      if (mixer || moving) requestFrame();
    }

    function resize() {
      const width = view.clientWidth;
      const height = view.clientHeight;
      if (!width || !height) return;
      renderer.setSize(width, height, false);
      camera.aspect = width / height;
      camera.updateProjectionMatrix();
      // Resizing clears the canvas, so draw now rather than a frame later.
      renderer.render(scene, camera);
    }
    new ResizeObserver(resize).observe(view);
    resize();

    // A trackpad pinch reaches WebKit pages as gesture events, not as wheel
    // events, so it zooms here.
    let pinchScale = 1;
    canvas.addEventListener('gesturestart', event => {
      event.preventDefault();
      pinchScale = 1;
    });
    canvas.addEventListener('gesturechange', event => {
      event.preventDefault();
      if (!(event.scale > 0)) return;
      controls.dollyIn(event.scale / pinchScale);
      pinchScale = event.scale;
    });
    canvas.addEventListener('gestureend', event => event.preventDefault());
    // Double-click puts the camera back where it started.
    canvas.addEventListener('dblclick', () => controls.reset());

    new THREE.GLTFLoader().load(payload.modelURL, show, progress, fail);

    function progress(event) {
      if (event.lengthComputable && event.total > 0) {
        showLoading('Loading model… ' + Math.round(100 * event.loaded / event.total) + '%');
      }
    }

    function show(gltf) {
      const model = gltf.scene || gltf.scenes[0];
      if (!model) {
        showMessage('Nothing to show', 'The model has no scene.');
        return;
      }
      scene.add(model);
      model.updateMatrixWorld(true);
      const bounds = new THREE.Box3().setFromObject(model);
      if (bounds.isEmpty()) {
        showMessage('Nothing to show', 'The model has nothing to draw.');
        return;
      }
      frame(bounds);
      if (gltf.animations.length) {
        mixer = new THREE.AnimationMixer(model);
        mixer.clipAction(gltf.animations[0]).play();
        mixer.update(0);
      }
      status.remove();
      // The first frame is drawn right away; later ones wait for the display
      // and come only while something moves.
      renderer.render(scene, camera);
      if (thumbnail) {
        root.dataset.rendered = '1';
        return;
      }
      if (mixer) requestFrame();
    }

    // Points the camera at the model from VIEW_DIRECTION, as close as it can
    // stand with every corner of the bounding box in view, then FRAME_MARGIN
    // farther back.
    function frame(bounds) {
      const center = bounds.getCenter(new THREE.Vector3());
      const radius = Math.max(bounds.getSize(new THREE.Vector3()).length() / 2, 1e-6);
      const back = new THREE.Vector3(...VIEW_DIRECTION).normalize();
      const right = new THREE.Vector3(0, 1, 0).cross(back).normalize();
      const up = new THREE.Vector3().crossVectors(back, right);
      const tanVertical = Math.tan(camera.fov * Math.PI / 360);
      const tanHorizontal = tanVertical * camera.aspect;
      let fit = 0;
      for (let i = 0; i < 8; i++) {
        const corner = new THREE.Vector3(
          i & 1 ? bounds.max.x : bounds.min.x,
          i & 2 ? bounds.max.y : bounds.min.y,
          i & 4 ? bounds.max.z : bounds.min.z).sub(center);
        // How far the corner sticks out toward the camera, and to the side.
        const toward = corner.dot(back);
        fit = Math.max(fit, toward + Math.abs(corner.dot(up)) / tanVertical,
                       toward + Math.abs(corner.dot(right)) / tanHorizontal);
      }
      const distance = Math.max(fit * FRAME_MARGIN, radius / 10);
      camera.position.copy(back).multiplyScalar(distance).add(center);
      controls.target.copy(center);
      controls.minDistance = radius / 20;
      controls.maxDistance = distance * 10;
      camera.near = radius / 100;
      camera.far = controls.maxDistance + radius * 2;
      camera.updateProjectionMatrix();
      controls.update();
      controls.saveState();
    }
  }

  function fail(error) {
    console.error(error);
    const detail = error && error.message ? error.message.replace(/^THREE\.GLTFLoader: /, '') : '';
    showMessage(CANT_SHOW, detail);
  }
})();
