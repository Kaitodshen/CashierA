{{flutter_js}}
{{flutter_build_config}}

// Use the matching CanvasKit files shipped alongside this build. A terminal
// on a local network may have no connection to the public Flutter CDN.
_flutter.loader.load({
  config: { canvasKitBaseUrl: "canvaskit/" },
  serviceWorkerSettings: {
    serviceWorkerVersion: {{flutter_service_worker_version}}
  }
});
