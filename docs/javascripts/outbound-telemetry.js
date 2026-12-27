(() => {
  "use strict";

  if (window.__vbOutboundTelemetryBound) {
    return;
  }
  window.__vbOutboundTelemetryBound = true;

  const REPO_NAME = "VPN-Bypass";

  const HOST_PROVIDERS = {
    "adguard-vpn.com": "adguard-vpn",
    "adguard-dns.io": "adguard-dns",
    "adguard.com": "adguard",
    "raycast.com": "raycast",
    "hostinger.com": "hostinger",
    "buymeacoffee.com": "buymeacoffee",
  };

  function hasPathPrefix(pathname, prefix) {
    return pathname === prefix || pathname.startsWith(`${prefix}/`);
  }

  function resolveProvider(anchor) {
    if (anchor.dataset && anchor.dataset.umamiProvider) {
      return anchor.dataset.umamiProvider;
    }

    let url;
    try {
      url = new URL(anchor.href, window.location.href);
    } catch {
      return null;
    }

    if (url.protocol !== "http:" && url.protocol !== "https:") {
      return null;
    }

    const host = url.hostname.toLowerCase().replace(/^www\./, "");

    if (Object.prototype.hasOwnProperty.call(HOST_PROVIDERS, host)) {
      return HOST_PROVIDERS[host];
    }

    const pathname = url.pathname.toLowerCase();

    if (host === "github.com" && hasPathPrefix(pathname, "/sponsors/geiserx")) {
      return "github-sponsors";
    }

    if (
      host === "geiserx.github.io" &&
      hasPathPrefix(pathname, "/referrals")
    ) {
      return "referrals-hub";
    }

    return null;
  }

  function handleOutboundClick(event) {
    if (event.type === "auxclick" && event.button !== 1) {
      return;
    }

    const target = event.target;
    const anchor =
      target && typeof target.closest === "function"
        ? target.closest("a[href]")
        : null;
    if (!anchor) {
      return;
    }

    const provider = resolveProvider(anchor);
    if (!provider) {
      return;
    }

    window.umami?.track("outbound-ref", {
      provider,
      repo: REPO_NAME,
      path: window.location.pathname,
    });
  }

  document.addEventListener("click", handleOutboundClick, true);
  document.addEventListener("auxclick", handleOutboundClick, true);
})();
