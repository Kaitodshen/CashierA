// Only this development host runs the test entry point.
if (location.hostname !== '127.0.0.1' || !navigator.locks) {
  document.body.textContent = 'Open this demo on 127.0.0.1 in a browser with Web Locks.';
} else {
  navigator.locks.request('cashiera-practice', {ifAvailable: true}, async lock => {
    if (!lock) {
      document.body.textContent = 'The test register is open in another tab. Close it and refresh here.';
      return;
    }
    const script = document.createElement('script');
    script.src = 'flutter_bootstrap.js';
    document.body.appendChild(script);
    await new Promise(resolve => window.addEventListener('pagehide',resolve,{once:true}));
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) location.reload();
  });
}
