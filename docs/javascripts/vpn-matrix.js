(() => {
  "use strict";

  const CONTAINER_ID = "vb-vpn-matrix";

  const ROW_META = {
    "adguard vpn": {
      protocols: ["proprietary"],
      behavior: "native",
      hardwareRouter: true,
    },
    "adguard dns": {
      protocols: ["proprietary"],
      behavior: "native",
      hardwareRouter: true,
    },
    "adguard ad blocker": {
      protocols: ["proprietary"],
      behavior: "kill-switch",
      hardwareRouter: false,
    },
    raycast: {
      protocols: ["proprietary"],
      behavior: "native",
      hardwareRouter: false,
    },
    "proton vpn": {
      protocols: ["wireguard", "openvpn", "ikev2", "proprietary"],
      behavior: "kill-switch",
      hardwareRouter: true,
    },
    nordvpn: {
      protocols: ["wireguard", "openvpn", "ikev2"],
      behavior: "kill-switch",
      hardwareRouter: true,
    },
    mullvad: {
      protocols: ["wireguard", "openvpn"],
      behavior: "kill-switch",
      hardwareRouter: true,
    },
    tailscale: {
      protocols: ["wireguard"],
      behavior: "native",
      hardwareRouter: true,
    },
    "gl.inet travel routers": {
      protocols: ["wireguard", "openvpn"],
      behavior: "native",
      hardwareRouter: true,
    },
  };

  function inferMeta(row) {
    const cells = row.querySelectorAll("td");
    const nameText = (cells[0]?.textContent || "").trim().toLowerCase();
    for (const [key, meta] of Object.entries(ROW_META)) {
      if (nameText.includes(key)) {
        return meta;
      }
    }

    const protocolText = (cells[1]?.textContent || "").toLowerCase();
    const behaviorText = (cells[2]?.textContent || "").toLowerCase();
    const routerText = (cells[3]?.textContent || "").toLowerCase();

    const protocols = [];
    if (protocolText.includes("wireguard")) protocols.push("wireguard");
    if (protocolText.includes("openvpn")) protocols.push("openvpn");
    if (protocolText.includes("ikev2")) protocols.push("ikev2");
    if (protocolText.includes("proprietary") || protocols.length === 0) {
      protocols.push("proprietary");
    }

    const behavior =
      behaviorText.includes("kill") || behaviorText.includes("transparent proxy")
        ? "kill-switch"
        : "native";

    const hardwareRouter =
      routerText.startsWith("yes") || routerText.includes("router cli");

    return { protocols, behavior, hardwareRouter };
  }

  function createSelectField(id, labelText, options) {
    const wrapper = document.createElement("label");
    wrapper.className = "vb-matrix__field";
    wrapper.setAttribute("for", id);

    const label = document.createElement("span");
    label.className = "vb-matrix__label";
    label.textContent = labelText;

    const select = document.createElement("select");
    select.id = id;
    select.className = "vb-matrix__select";

    for (const opt of options) {
      const optionEl = document.createElement("option");
      optionEl.value = opt.value;
      optionEl.textContent = opt.label;
      select.appendChild(optionEl);
    }

    wrapper.appendChild(label);
    wrapper.appendChild(select);
    return { wrapper, select };
  }

  function enhanceMatrix(container) {
    if (!container || container.dataset.vbMatrixReady === "true") {
      return;
    }

    const table = container.querySelector("table");
    const tbody = table?.querySelector("tbody");
    if (!table || !tbody) {
      return;
    }

    const rows = Array.from(tbody.querySelectorAll("tr"));
    if (rows.length === 0) {
      return;
    }

    const entries = rows.map((row) => ({
      row,
      meta: inferMeta(row),
      searchText: (row.textContent || "").toLowerCase(),
    }));

    const controls = document.createElement("div");
    controls.className = "vb-matrix__controls";
    controls.setAttribute("role", "region");
    controls.setAttribute("aria-label", "Compatibility matrix filters");

    const protocolField = createSelectField(
      "vb-filter-protocol",
      "Protocol",
      [
        { value: "all", label: "All protocols" },
        { value: "wireguard", label: "WireGuard" },
        { value: "openvpn", label: "OpenVPN" },
        { value: "ikev2", label: "IKEv2" },
        { value: "proprietary", label: "Proprietary" },
      ]
    );

    const behaviorField = createSelectField(
      "vb-filter-behavior",
      "macOS split-tunnel",
      [
        { value: "all", label: "All behaviors" },
        { value: "native", label: "Native coexistence" },
        { value: "kill-switch", label: "Kill-switch / proxy notes" },
      ]
    );

    const routerField = createSelectField(
      "vb-filter-router",
      "Hardware router",
      [
        { value: "all", label: "All options" },
        { value: "yes", label: "Router option available" },
        { value: "no", label: "macOS / software only" },
      ]
    );

    const searchWrapper = document.createElement("label");
    searchWrapper.className = "vb-matrix__field vb-matrix__field--search";
    searchWrapper.setAttribute("for", "vb-filter-search");

    const searchLabel = document.createElement("span");
    searchLabel.className = "vb-matrix__label";
    searchLabel.textContent = "Search";

    const searchInput = document.createElement("input");
    searchInput.id = "vb-filter-search";
    searchInput.type = "search";
    searchInput.className = "vb-matrix__search";
    searchInput.placeholder = "Filter provider or notes…";
    searchInput.autocomplete = "off";

    searchWrapper.appendChild(searchLabel);
    searchWrapper.appendChild(searchInput);

    controls.appendChild(protocolField.wrapper);
    controls.appendChild(behaviorField.wrapper);
    controls.appendChild(routerField.wrapper);
    controls.appendChild(searchWrapper);

    const statusBar = document.createElement("div");
    statusBar.className = "vb-matrix__meta";

    const countEl = document.createElement("span");
    countEl.className = "vb-matrix__count";
    countEl.setAttribute("aria-live", "polite");

    const resetBtn = document.createElement("button");
    resetBtn.type = "button";
    resetBtn.className = "vb-matrix__reset";
    resetBtn.textContent = "Reset filters";
    resetBtn.hidden = true;

    statusBar.appendChild(countEl);
    statusBar.appendChild(resetBtn);

    const emptyState = document.createElement("p");
    emptyState.className = "vb-matrix__empty";
    emptyState.textContent = "No VPNs, routers, or companion tools match the active filters.";
    emptyState.hidden = true;

    const tableWrapper = table.closest(".md-typeset__scrollwrap") || table;
    container.insertBefore(controls, tableWrapper);
    container.insertBefore(statusBar, tableWrapper);
    container.appendChild(emptyState);

    function applyFilters() {
      const protocol = protocolField.select.value;
      const behavior = behaviorField.select.value;
      const router = routerField.select.value;
      const query = searchInput.value.trim().toLowerCase();

      let visible = 0;

      for (const entry of entries) {
        const matchesProtocol =
          protocol === "all" || entry.meta.protocols.includes(protocol);
        const matchesBehavior =
          behavior === "all" || entry.meta.behavior === behavior;
        const matchesRouter =
          router === "all" ||
          (router === "yes" && entry.meta.hardwareRouter) ||
          (router === "no" && !entry.meta.hardwareRouter);
        const matchesQuery = query === "" || entry.searchText.includes(query);

        const show =
          matchesProtocol && matchesBehavior && matchesRouter && matchesQuery;
        entry.row.hidden = !show;
        if (show) {
          visible += 1;
        }
      }

      const filtered =
        protocol !== "all" ||
        behavior !== "all" ||
        router !== "all" ||
        query !== "";

      countEl.textContent = `Showing ${visible} of ${entries.length} entries`;
      resetBtn.hidden = !filtered;
      emptyState.hidden = visible > 0;
    }

    protocolField.select.addEventListener("change", applyFilters);
    behaviorField.select.addEventListener("change", applyFilters);
    routerField.select.addEventListener("change", applyFilters);
    searchInput.addEventListener("input", applyFilters);

    resetBtn.addEventListener("click", () => {
      protocolField.select.value = "all";
      behaviorField.select.value = "all";
      routerField.select.value = "all";
      searchInput.value = "";
      applyFilters();
      searchInput.focus();
    });

    container.dataset.vbMatrixReady = "true";
    applyFilters();
  }

  function init() {
    const container = document.getElementById(CONTAINER_ID);
    if (container) {
      enhanceMatrix(container);
    }
  }

  if (typeof window.document$ !== "undefined" && window.document$.subscribe) {
    window.document$.subscribe(init);
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
