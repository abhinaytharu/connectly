<script lang="ts">
  import { invoke } from "@tauri-apps/api/core";
  import { open } from "@tauri-apps/plugin-dialog";
  import QRCode from "qrcode";
  import connectlyIcon from "../../assets/connectly-icon.svg";

  type Mode = "send" | "receive";

  interface ShareSession {
    url: string;
    mode: Mode;
    saveDirectory: string | null;
    ip: string;
    reachable: boolean;
  }

  interface SessionStatus {
    phoneConnected: boolean;
    reachable: boolean;
    ip: string;
    url: string;
    mode: Mode;
    progress: ProgressInfo | null;
  }

  interface ProgressInfo {
    direction: string;
    fileName: string;
    bytesDone: number;
    bytesTotal: number;
    percent: number;
    rateBytesPerSec: number;
    etaSeconds: number | null;
    active: boolean;
  }

  interface SelectedFile {
    name: string;
    path: string;
  }

  interface ReceivedFile {
    name: string;
    size: number;
  }

  let mode = $state<Mode>("receive");
  let session = $state<ShareSession | null>(null);
  let selectedFiles = $state<SelectedFile[]>([]);
  let receivedFiles = $state<ReceivedFile[]>([]);
  let qrCode = $state("");
  let phoneConnected = $state(false);
  let sessionReachable = $state(false);
  let progress = $state<ProgressInfo | null>(null);
  let busy = $state(false);
  let errorMessage = $state("");
  let copied = $state(false);
  let pollingTimer: ReturnType<typeof setInterval> | undefined;

  async function chooseFiles() {
    errorMessage = "";
    try {
      const selected = await open({ multiple: true, directory: false });
      if (!selected) return;
      const paths = Array.isArray(selected) ? selected : [selected];
      selectedFiles = paths.map((path) => ({
        name: path.split(/[\\/]/).pop() || path,
        path,
      }));
    } catch (error) {
      errorMessage = `Could not open the file picker: ${String(error)}`;
    }
  }

  async function startSharing() {
    if (busy || (mode === "send" && selectedFiles.length === 0)) return;
    busy = true;
    errorMessage = "";
    try {
      const currentSession = await invoke<ShareSession>("start_sharing", {
        mode,
        paths: mode === "send" ? selectedFiles.map((file) => file.path) : [],
      });
      session = currentSession;
      qrCode = await makeQr(currentSession.url);
      phoneConnected = false;
      progress = null;
      sessionReachable = currentSession.reachable;
      receivedFiles = [];
      pollingTimer = setInterval(() => {
        void refreshStatus();
      }, 1500);
    } catch (error) {
      errorMessage = `Could not start sharing: ${String(error)}`;
      try {
        await invoke("stop_sharing");
      } catch (stopError) {
        errorMessage += ` The server may still be running: ${String(stopError)}`;
      }
      session = null;
      qrCode = "";
      phoneConnected = false;
      sessionReachable = false;
      stopPolling();
    } finally {
      busy = false;
    }
  }

  async function refreshStatus() {
    if (!session) {
      stopPolling();
      return;
    }
    try {
      const status = await invoke<SessionStatus>("get_session_status");
      phoneConnected = status.phoneConnected;
      sessionReachable = status.reachable;
      progress =
        status.progress &&
        (status.progress.active ||
          (status.progress.bytesTotal > 0 &&
            status.progress.bytesDone >= status.progress.bytesTotal))
          ? status.progress
          : null;
      if (mode === "receive") {
        receivedFiles = await invoke<ReceivedFile[]>("get_received_files");
      }
    } catch (error) {
      errorMessage = `Could not refresh session status: ${String(error)}`;
      stopPolling();
    }
  }

  async function stopSharing(): Promise<boolean> {
    stopPolling();
    busy = true;
    try {
      await invoke("stop_sharing");
      session = null;
      qrCode = "";
      phoneConnected = false;
      sessionReachable = false;
      progress = null;
      receivedFiles = [];
      return true;
    } catch (error) {
      errorMessage = `Could not stop sharing: ${String(error)}`;
      return false;
    } finally {
      busy = false;
    }
  }

  async function selectMode(nextMode: Mode) {
    if (mode === nextMode || busy) return;
    if (session && !(await stopSharing())) return;
    mode = nextMode;
    errorMessage = "";
  }

  async function copyLink() {
    if (!session) return;
    try {
      await navigator.clipboard.writeText(session.url);
      copied = true;
      setTimeout(() => (copied = false), 1800);
    } catch (error) {
      errorMessage = `Could not copy the link: ${String(error)}`;
    }
  }

  function stopPolling() {
    if (pollingTimer) {
      clearInterval(pollingTimer);
      pollingTimer = undefined;
    }
  }

  async function makeQr(text: string) {
    return QRCode.toDataURL(text, {
      errorCorrectionLevel: "M",
      margin: 2,
      width: 256,
      color: { dark: "#17231f", light: "#ffffff" },
    });
  }

  function formatSize(size: number) {
    if (size < 1024) return `${size} B`;
    if (size < 1024 * 1024) return `${(size / 1024).toFixed(1)} KB`;
    if (size < 1024 * 1024 * 1024) return `${(size / (1024 * 1024)).toFixed(1)} MB`;
    return `${(size / (1024 * 1024 * 1024)).toFixed(1)} GB`;
  }

  function formatEta(seconds: number) {
    if (seconds < 60) return `${Math.max(1, Math.ceil(seconds))}s left`;
    return `${Math.floor(seconds / 60)}m ${String(Math.round(seconds % 60)).padStart(2, "0")}s left`;
  }
</script>

<svelte:head>
  <title>Connectly — local file transfer</title>
  <meta
    name="description"
    content="Send files between nearby devices over your local Wi-Fi network."
  />
</svelte:head>

<div class="app-shell">
  <header class="topbar">
    <a class="brand" href="/" aria-label="Connectly home">
      <span class="brand-mark" aria-hidden="true">
        <img src={connectlyIcon} alt="" />
      </span>
      <span>connectly</span>
    </a>
    <div class:active={session} class="connection-status">
      <span class="status-dot"></span>
      {session ? "Ready to connect" : "On this device"}
    </div>
  </header>

  <main>
    <section class="intro">
      <div class="eyebrow"><span></span> PRIVATE. NEARBY. SIMPLE.</div>
      <h1>Files move better<br />when they’re <em>together.</em></h1>
      <p>Send directly between devices on the same Wi-Fi. No accounts, cables, or cloud uploads.</p>
    </section>

    <section class="transfer-card" aria-label="File transfer">
      <div class="transfer-controls">
        <div class="action-panel">
          <div class="mode-switch" role="tablist" aria-label="Transfer direction">
            <button
              class:chosen={mode === "receive"}
              role="tab"
              aria-selected={mode === "receive"}
              onclick={() => selectMode("receive")}
            >
              <span class="tab-icon receive-icon" aria-hidden="true">↓</span>
              Receive
            </button>
            <button
              class:chosen={mode === "send"}
              role="tab"
              aria-selected={mode === "send"}
              onclick={() => selectMode("send")}
            >
              <span class="tab-icon send-icon" aria-hidden="true">↑</span>
              Send
            </button>
          </div>

          {#if mode === "receive"}
            <div class="mode-copy">
            <div class="section-kicker">PHONE TO PC</div>
            <h2>Receive files</h2>
            <p>Let your phone send files straight to this computer.</p>
            <div class="steps">
              <div><span>1</span><p>Start a receiving session</p></div>
              <div><span>2</span><p>Scan the QR code with your phone camera</p></div>
              <div><span>3</span><p>Choose files in your phone’s browser</p></div>
            </div>
            {#if session?.saveDirectory}
              <div class="destination">
                <span class="destination-icon" aria-hidden="true">⌂</span>
                <div><small>SAVING TO</small><span>{session.saveDirectory}</span></div>
              </div>
            {/if}
            {#if receivedFiles.length}
              <div class="received-list">
                <div class="list-heading">Received this session <span>{receivedFiles.length}</span></div>
                {#each receivedFiles as file}
                  <div class="file-row"><span class="file-symbol" aria-hidden="true">↙</span><span>{file.name}</span><small>{formatSize(file.size)}</small></div>
                {/each}
              </div>
            {/if}
            {#if session}
              <button class="primary-button stop-button" onclick={stopSharing} disabled={busy}>Stop receiving</button>
            {:else}
              <button class="primary-button" onclick={startSharing} disabled={busy}>
                {busy ? "Starting…" : "Start receiving"}
                <span aria-hidden="true">→</span>
              </button>
            {/if}
            </div>
          {:else}
            <div class="mode-copy">
            <div class="section-kicker">PC TO PHONE</div>
            <h2>Send files</h2>
            <p>Pick files on this computer, then scan the code to download them.</p>
            {#if selectedFiles.length}
              <div class="selected-list">
                <div class="list-heading">Selected files <span>{selectedFiles.length}</span></div>
                {#each selectedFiles as file}
                  <div class="file-row"><span class="file-symbol" aria-hidden="true">↗</span><span>{file.name}</span></div>
                {/each}
              </div>
            {:else}
              <button class="file-picker" onclick={chooseFiles} disabled={busy}>
                <span class="plus-icon" aria-hidden="true">+</span>
                <span><strong>Choose files</strong><small>Browse this computer</small></span>
                <span class="file-arrow" aria-hidden="true">→</span>
              </button>
            {/if}
            {#if selectedFiles.length}
              <button class="change-files" onclick={chooseFiles} disabled={busy || !!session}>Add or change files</button>
            {/if}
            <div class="steps send-steps">
              <div><span>1</span><p>Select one or more files</p></div>
              <div><span>2</span><p>Start sharing and scan the QR code</p></div>
              <div><span>3</span><p>Tap a file to download on your phone</p></div>
            </div>
            {#if session}
              <button class="primary-button stop-button" onclick={stopSharing} disabled={busy}>Stop sharing</button>
            {:else}
              <button class="primary-button" onclick={startSharing} disabled={busy || selectedFiles.length === 0}>
                {busy ? "Starting…" : "Start sharing"}
                <span aria-hidden="true">→</span>
              </button>
            {/if}
            </div>
          {/if}
          {#if progress}
            <div class="progress-box">
              <div class="progress-head">
                <span>{progress.direction === "upload" ? "Receiving" : "Sending"}: {progress.fileName}</span>
                <span>{Math.round(progress.percent)}%</span>
              </div>
              <div class="progress-track">
                <div
                  class="progress-fill"
                  class:indeterminate={progress.bytesTotal === 0}
                  style="width: {progress.bytesTotal === 0 ? 100 : Math.min(100, progress.percent)}%"
                ></div>
              </div>
              <div class="progress-meta">
                <span>{formatSize(progress.bytesDone)}{#if progress.bytesTotal > 0} / {formatSize(progress.bytesTotal)}{/if}</span>
                <span>{formatSize(progress.rateBytesPerSec)}/s</span>
                <span>{progress.etaSeconds === null ? (progress.bytesTotal > 0 && progress.bytesDone >= progress.bytesTotal ? "done" : "estimating…") : formatEta(progress.etaSeconds)}</span>
              </div>
            </div>
          {/if}
        </div>

        <div class="qr-panel">
          {#if session && qrCode}
            <div class="qr-ready">
              <div class="qr-heading"><span class="live-dot"></span> {phoneConnected ? "PHONE CONNECTED" : "YOUR QR CODE IS READY"}</div>
              <p class="conn-status" class:ok={phoneConnected} class:warn={!sessionReachable && !phoneConnected}>
                {#if phoneConnected}
                  ✓ Phone connected — devices can talk
                {:else if sessionReachable}
                  Waiting for your phone to scan…
                {:else}
                  ⚠ Network check failed — this PC may not be reachable
                {/if}
              </p>
              <div class="qr-frame"><img src={qrCode} alt="Scan to connect to this file transfer" /></div>
              <p class="scan-instruction">Open your phone camera and point it at this code.</p>
              <button class="link-button" onclick={copyLink}>{copied ? "Link copied" : "Copy link"} <span aria-hidden="true">↗</span></button>
              {#if mode === "receive" && receivedFiles.length}
                <p class="transfer-note"><span class="live-dot"></span>{receivedFiles.length} {receivedFiles.length === 1 ? "file" : "files"} received</p>
              {/if}
            </div>
          {:else}
            <div class="qr-empty">
              <div class="qr-placeholder" aria-hidden="true">
                <span></span><span></span><span></span><span></span><span></span><span></span><span></span><span></span><span></span>
              </div>
              <strong>Your QR code appears here</strong>
              <p>{mode === "receive" ? "Start receiving to connect your phone." : "Choose files and start sharing to connect."}</p>
            </div>
          {/if}
          <div class="network-note">
            <span class="wifi-icon" aria-hidden="true">⌁</span>
            <span>Both devices need to be on the same Wi-Fi network.</span>
          </div>
        </div>
      </div>
    </section>

    {#if errorMessage}
      <div class="error-banner" role="alert">
        <span>{errorMessage}</span>
        <button aria-label="Dismiss error" onclick={() => (errorMessage = "")}>×</button>
      </div>
    {/if}
  </main>

  <footer>
    <span>Connectly</span>
    <span class="footer-divider"></span>
    <span>Your files stay on your local network.</span>
  </footer>
</div>

<style>
  :global(*) { box-sizing: border-box; }
  :global(body) {
    margin: 0;
    min-width: 320px;
    min-height: 100vh;
    background: #f5f7f5;
    color: #17231f;
    font-family: Inter, ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
    -webkit-font-smoothing: antialiased;
  }
  :global(button) { font: inherit; }
  .app-shell { width: min(1120px, calc(100% - 72px)); margin: 0 auto; }
  .topbar { height: 84px; display: flex; align-items: center; justify-content: space-between; border-bottom: 1px solid #e8ece8; }
  .brand { display: flex; align-items: center; gap: 11px; color: #1c3028; font-size: 19px; font-weight: 750; letter-spacing: -.04em; text-decoration: none; }
  .brand-mark { width: 34px; height: 34px; display: grid; place-items: center; border-radius: 11px; background: #237853; }
  .brand-mark img { display: block; width: 100%; height: 100%; border-radius: inherit; }
  .connection-status { display: flex; align-items: center; gap: 8px; padding: 8px 12px; border: 1px solid #e4e9e5; border-radius: 999px; background: #fff; color: #6d7b73; font-size: 12px; font-weight: 550; }
  .status-dot, .live-dot { width: 7px; height: 7px; border-radius: 50%; background: #a7b3ac; }
  .connection-status.active .status-dot, .live-dot { background: #38a273; box-shadow: 0 0 0 3px #38a2731a; }
  main { padding: 55px 0 0; }
  .intro { max-width: 630px; margin-bottom: 34px; }
  .eyebrow, .section-kicker { color: #347c5c; font-size: 10px; font-weight: 750; letter-spacing: .14em; }
  .eyebrow { display: flex; align-items: center; gap: 8px; }
  .eyebrow span { width: 19px; height: 2px; background: #50a279; }
  h1 { margin: 17px 0 13px; font-size: clamp(42px, 5.2vw, 61px); line-height: 1.04; letter-spacing: -.064em; font-weight: 680; }
  h1 em { color: #37815e; font-style: normal; }
  .intro > p { max-width: 470px; margin: 0; color: #718078; font-size: 15px; line-height: 1.6; }
  .transfer-card { padding: 11px; border: 1px solid #e5eae6; border-radius: 23px; background: #fff; box-shadow: 0 15px 50px #173a2910; }
  .transfer-controls { display: grid; grid-template-columns: minmax(0, 1fr) minmax(300px, .82fr); min-height: 414px; }
  .action-panel { padding: 27px 32px 28px; }
  .mode-copy { padding: 0; }
  .mode-switch { display: flex; gap: 5px; width: fit-content; padding: 4px; border: 1px solid #e6ebe7; border-radius: 13px; background: #f7f9f7; }
  .mode-switch button { display: flex; align-items: center; gap: 8px; padding: 8px 13px; border: 0; border-radius: 9px; background: transparent; color: #728078; font-size: 13px; font-weight: 620; cursor: pointer; transition: background .16s, color .16s, box-shadow .16s; }
  .mode-switch button.chosen { background: white; color: #244b38; box-shadow: 0 1px 5px #1e3b2b18; }
  .tab-icon { font-size: 17px; font-weight: 700; }
  .receive-icon { color: #3a9068; }
  .send-icon { color: #5183bd; }
  .section-kicker { margin-top: 30px; color: #89978f; font-size: 9px; }
  h2 { margin: 7px 0 7px; font-size: 25px; letter-spacing: -.04em; }
  .mode-copy > p { margin: 0; color: #7a8880; font-size: 13px; line-height: 1.55; }
  .steps { display: grid; gap: 12px; margin: 22px 0 21px; }
  .steps > div { display: flex; align-items: center; gap: 11px; }
  .steps > div > span { display: grid; width: 22px; height: 22px; place-items: center; flex: 0 0 auto; border: 1px solid #e2e9e4; border-radius: 50%; color: #58826a; font-size: 10px; font-weight: 650; }
  .steps p { margin: 0; color: #58675f; font-size: 12px; }
  .primary-button { width: 100%; min-height: 47px; display: flex; align-items: center; justify-content: space-between; padding: 0 16px; border: 0; border-radius: 11px; background: #267750; color: white; font-size: 13px; font-weight: 650; cursor: pointer; transition: background .16s, transform .16s; }
  .primary-button:hover:not(:disabled) { background: #1c6843; transform: translateY(-1px); }
  .primary-button:disabled { background: #aebdb4; cursor: not-allowed; }
  .primary-button > span { font-size: 18px; font-weight: 400; }
  .stop-button { justify-content: center; border: 1px solid #eadedd; background: #fff; color: #a84c45; }
  .stop-button:hover:not(:disabled) { border-color: #e4c4c0; background: #fff8f7; color: #953f38; }
  .qr-panel { position: relative; display: flex; min-height: 414px; flex-direction: column; align-items: center; justify-content: center; padding: 26px; border-radius: 15px; background: #f5f8f5; }
  .qr-ready, .qr-empty { display: flex; width: 100%; flex-direction: column; align-items: center; text-align: center; }
  .qr-heading { display: flex; align-items: center; gap: 8px; margin-bottom: 14px; color: #648071; font-size: 9px; font-weight: 750; letter-spacing: .13em; }
  .qr-frame { display: grid; width: 216px; height: 216px; place-items: center; padding: 10px; border: 1px solid #e8ede8; border-radius: 16px; background: white; box-shadow: 0 5px 16px #2746320b; }
  .qr-frame img { display: block; width: 100%; height: 100%; image-rendering: pixelated; }
  .scan-instruction { margin: 14px 0 3px; color: #697970; font-size: 12px; }
  .link-button { padding: 5px 8px; border: 0; background: transparent; color: #357c59; font-size: 12px; font-weight: 650; cursor: pointer; }
  .link-button span { margin-left: 3px; }
  .qr-empty { gap: 12px; }
  .qr-placeholder { display: grid; width: 95px; height: 95px; grid-template-columns: repeat(3, 1fr); gap: 7px; padding: 9px; border: 1px solid #e1e9e3; border-radius: 17px; background: #fff; }
  .qr-placeholder span { border-radius: 4px; background: #dce8df; }
  .qr-placeholder span:nth-child(1), .qr-placeholder span:nth-child(3), .qr-placeholder span:nth-child(7), .qr-placeholder span:nth-child(9) { background: #a8c7b1; }
  .qr-placeholder span:nth-child(5) { background: #4a946b; }
  .qr-empty strong { margin-top: 3px; color: #42584b; font-size: 13px; }
  .qr-empty p { max-width: 210px; margin: -5px 0 0; color: #87948c; font-size: 11px; line-height: 1.5; }
  .network-note { position: absolute; right: 12px; bottom: 11px; left: 12px; display: flex; align-items: center; justify-content: center; gap: 7px; color: #849188; font-size: 10px; }
  .wifi-icon { color: #629276; font-size: 19px; line-height: 0; transform: rotate(90deg); }
  .file-picker { width: 100%; display: flex; align-items: center; gap: 12px; margin-top: 20px; padding: 13px; border: 1px dashed #bbd0c1; border-radius: 12px; background: #f8fbf8; color: inherit; text-align: left; cursor: pointer; }
  .file-picker:disabled, .change-files:disabled { opacity: .6; cursor: not-allowed; }
  .plus-icon { display: grid; width: 35px; height: 35px; place-items: center; border-radius: 10px; background: #e8f3eb; color: #38835c; font-size: 22px; font-weight: 350; }
  .file-picker strong, .file-picker small { display: block; }
  .file-picker strong { color: #42644e; font-size: 12px; }
  .file-picker small { margin-top: 3px; color: #8a968e; font-size: 10px; }
  .file-arrow { margin-left: auto; color: #638670; }
  .selected-list, .received-list { margin-top: 16px; }
  .list-heading { display: flex; align-items: center; gap: 7px; margin-bottom: 7px; color: #718078; font-size: 10px; font-weight: 650; }
  .list-heading > span { display: inline-grid; min-width: 17px; height: 17px; place-items: center; padding: 0 4px; border-radius: 99px; background: #e8f2eb; color: #377c57; font-size: 9px; }
  .file-row { display: flex; min-width: 0; align-items: center; gap: 8px; padding: 7px 0; border-top: 1px solid #eff2ef; color: #4d5e54; font-size: 11px; }
  .file-row > span:nth-child(2) { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .file-row small { margin-left: auto; color: #8a968e; font-size: 10px; }
  .file-symbol { width: 19px; height: 19px; display: grid; flex: 0 0 auto; place-items: center; border-radius: 6px; background: #edf5ef; color: #478260; }
  .change-files { margin: 9px 0 0; padding: 0; border: 0; background: transparent; color: #357c59; font-size: 11px; font-weight: 650; cursor: pointer; }
  .send-steps { margin: 18px 0; }
  .destination { display: flex; align-items: center; gap: 9px; margin: 16px 0 0; padding: 10px; border-radius: 10px; background: #f3f7f3; }
  .destination-icon { color: #4b8762; font-size: 18px; }
  .destination div { min-width: 0; }
  .destination small, .destination span { display: block; }
  .destination small { color: #8a968e; font-size: 8px; font-weight: 700; letter-spacing: .1em; }
  .destination div > span { overflow: hidden; margin-top: 3px; color: #57665d; font-size: 10px; text-overflow: ellipsis; white-space: nowrap; }
  .progress-box { margin-top: 18px; padding: 12px; border: 1px solid #e2ebe4; border-radius: 12px; background: #f8fbf8; }
  .progress-head { display: flex; justify-content: space-between; gap: 10px; font-size: 12px; font-weight: 650; color: #2c4638; }
  .progress-head span:first-child { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .progress-track { height: 9px; margin: 9px 0 8px; border-radius: 999px; background: #dfe9e1; overflow: hidden; }
  .progress-fill { height: 100%; border-radius: 999px; background: #2c7a54; transition: width .3s ease; }
  .progress-fill.indeterminate { animation: progress-slide 1.2s ease-in-out infinite; }
  @keyframes progress-slide { 0% { transform: translateX(-60%); } 100% { transform: translateX(160%); } }
  .progress-meta { display: flex; justify-content: space-between; gap: 8px; font-size: 11px; color: #718078; }
  .conn-status { margin: 0 0 12px; font-size: 12px; color: #718078; }
  .conn-status.ok { color: #237853; font-weight: 650; }
  .conn-status.warn { color: #a35b12; font-weight: 650; }
  .transfer-note { display: flex; align-items: center; gap: 8px; margin: 12px 0 0; color: #61786a; font-size: 11px; }
  .error-banner { display: flex; align-items: center; justify-content: space-between; gap: 18px; margin-top: 14px; padding: 12px 15px; border: 1px solid #f0d7d4; border-radius: 11px; background: #fff8f7; color: #9b4139; font-size: 12px; }
  .error-banner button { border: 0; background: transparent; color: inherit; font-size: 20px; cursor: pointer; }
  footer { display: flex; align-items: center; justify-content: center; gap: 10px; padding: 25px 0 30px; color: #9aa59e; font-size: 10px; }
  footer > span:first-child { color: #6f8275; font-weight: 650; }
  .footer-divider { width: 3px; height: 3px; border-radius: 50%; background: #b7c0ba; }
  @media (max-width: 760px) {
    .app-shell { width: min(100% - 36px, 570px); }
    .topbar { height: 70px; }
    main { padding-top: 39px; }
    .intro { margin-bottom: 25px; }
    .transfer-controls { grid-template-columns: 1fr; }
    .action-panel { padding: 22px 20px; }
    .section-kicker { margin-top: 24px; }
    .qr-panel { min-height: 340px; }
    .qr-frame { width: 200px; height: 200px; }
  }
  @media (max-width: 400px) {
    .app-shell { width: calc(100% - 24px); }
    h1 { font-size: 39px; }
    .action-panel { padding-right: 14px; padding-left: 14px; }
    .connection-status { font-size: 10px; }
  }
</style>
