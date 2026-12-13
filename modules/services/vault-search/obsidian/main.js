// Vault AI Search - Obsidian client for the fleet vault-search server
// (modules/services/vault-search.nix). This file is the plugin's whole logic;
// manifest.json sits beside it. Zero dependencies, no bundler: Obsidian loads
// CommonJS from .obsidian/plugins/<id>/main.js directly, and `obsidian` + `electron`
// are provided by the app at runtime (never bundled).
//
// Why a thin remote client and not local embeddings: the vault IS the syncthing
// share, hp embeds each note ONCE through the fleet gateway, and every device
// queries that one index. No per-device model, no per-device index, no re-embed
// storm from the laptop and phone each maintaining their own (the exact failure
// mode the plugin-route was chosen over). Only the query text leaves the device,
// to your own FutureLab GPUs via OmniRoute - the same boundary mnemopi draws.
//
// Auth: the server's /search gate accepts a token-free call from loopback but
// requires X-Vault-Token for anything arriving through Traefik. Obsidian dials
// https://vault-search.hp over the tailnet, so the token IS sent. It is stored in
// this plugin's data.json INSIDE <vault>/.obsidian/ - which the Syncthing share
// excludes (hosts/legion5 ignorePatterns ["/.obsidian"]), so it never syncs to
// another device, and it is not the gateway key (a separate revocable gate).
"use strict";

const obsidian = require("obsidian");
const { Plugin, PluginSettingTab, Setting, ItemView, SuggestModal, MarkdownView, requestUrl } = obsidian;

const VIEW_TYPE = "vault-search-results-view";

const DEFAULTS = {
  // hp's Traefik route (the fleet server; the module publishes it as
  // vault-search.<domain>). Change per device only if you run the server elsewhere.
  baseUrl: "https://vault-search.hp",
  token: "",
  topK: 8,
  openSide: false, // open results beside the current leaf vs. replace it
};

module.exports = class VaultSearchPlugin extends Plugin {
  async onload() {
    await this.loadSettings();

    this.registerView(VIEW_TYPE, (leaf) => new ResultsView(leaf, this));

    // The query box: type, pick a result, it opens the note at the hit line.
    this.addCommand({
      id: "vault-search-query",
      name: "Semantic search the vault",
      callback: () => this.openQueryModal(),
    });

    // Same query, but seeded with the current selection (the "what does the vault
    // say about THIS" gesture) - like Quick Ask but against your own notes.
    this.addCommand({
      id: "vault-search-selection",
      name: "Find related notes for the selection",
      editorCallback: (editor) => {
        const sel = editor.getSelection().trim();
        this.openQueryModal(sel);
      },
    });

    // A permanent results sidebar (survives between searches, like Search).
    this.addRibbonIcon("sparkle", "Vault AI Search", () => {
      this.activateResultsView();
    });

    this.addSettingTab(new VaultSearchSettingTab(this.app, this));
  }

  onunload() {
    this.app.workspace.detachLeavesOfType(VIEW_TYPE);
  }

  async loadSettings() {
    this.settings = Object.assign({}, DEFAULTS, (await this.loadData()) || {});
  }

  async saveSettings() {
    await this.saveData(this.settings);
  }

  // ---- the network call --------------------------------------------------------
  // requestUrl (not fetch): Obsidian proxies it through the app's net module, so
  // the tailnet TLS name + the cross-origin POST both just work; fetch from the
  // renderer would trip CORS/CSP on the desktop and has no tailnet on mobile.
  async search(query, k) {
    const base = (this.settings.baseUrl || "").replace(/\/+$/, "");
    if (!base) throw new Error("vault-search: set the server URL in settings");
    const headers = { "Content-Type": "application/json" };
    if (this.settings.token) headers["X-Vault-Token"] = this.settings.token;
    const res = await requestUrl({
      url: base + "/search",
      method: "POST",
      headers,
      body: JSON.stringify({ q: query, k: k || this.settings.topK }),
      throw: false,
    });
    if (res.status === 401) throw new Error("401 - the X-Vault-Token is missing/wrong (settings)");
    if (res.status >= 400) throw new Error("server returned " + res.status);
    let data;
    try {
      data = res.json;
    } catch (e) {
      throw new Error("non-JSON response from " + base + "/search");
    }
    if (data && data.error && !(data.results && data.results.length)) throw new Error(data.error);
    return (data && data.results) || [];
  }

  // ---- query UX ----------------------------------------------------------------
  openQueryModal(prefill) {
    const plugin = this;
    class SearchModal extends SuggestModal {
      getSuggestions(query) {
        if (!query || query.trim().length < 2) return [];
        // ONE in-flight query per modal, debounced: SuggestModal re-fires this
        // on every keystroke, and a gateway embedding round trip per character
        // both spams the fleet endpoint and (with cancellation) churns window
        // frames - the 1.15.1 main-process webRequest gate crashes on detached
        // frames (uncaught "reading 'origin'", Obsidian forum 2026-12-06). The
        // newest keystroke wins; stale answers are dropped by sequence number.
        if (this._pending && this._pending.query === query) return this._pending.promise;
        const seq = (this._seq = (this._seq || 0) + 1);
        const promise = new Promise((resolve) => {
          clearTimeout(this._timer);
          this._timer = setTimeout(() => {
            if (seq !== this._seq) return resolve([]);
            plugin
              .search(query.trim())
              .catch(() => [])
              .then((r) => resolve(seq === this._seq ? r : []));
          }, 350);
        });
        this._pending = { query, promise };
        return promise;
      }
      renderSuggestion(r, el) {
        el.createEl("div", { text: r.path + "  :  " + (r.line != null ? r.line : "?"), cls: "vs-path" });
        el.createEl("small", { text: (r.snippet || "").replace(/\s+/g, " ").slice(0, 220) });
      }
      onChooseSuggestion(r) {
        plugin.openResult(r);
      }
      onOpen() {
        if (prefill) {
          this.inputEl.value = prefill;
          this.inputEl.dispatchEvent(new Event("input"));
        }
      }
    }
    const modal = new SearchModal(this.app);
    modal.setPlaceholder(prefill ? "related notes for the selection…" : "Search your notes semantically…");
    modal.open();
  }

  openResult(r) {
    // Open at the hit line: openLinkText resolves the vault-relative path; the
    // cursor then lands on the chunk's first line (1-based in the db, 0 in the
    // editor). No leaf pre-created - openLinkText decides where it opens.
    this.app.workspace.openLinkText(r.path, "/", this.settings.openSide).then(() => {
      const view = this.app.workspace.getActiveViewOfType(MarkdownView);
      if (!view || r.line == null) return;
      const cm = view.editor;
      const pos = { line: Math.max(0, r.line - 1), ch: 0 };
      try {
        cm.setCursor(pos);
        cm.scrollIntoView(pos, true);
      } catch (e) {
        /* editor not ready; the file still opened, good enough */
      }
    });
  }

  activateResultsView() {
    const existing = this.app.workspace.getLeavesOfType(VIEW_TYPE);
    if (existing.length) return existing[0];
    return this.app.workspace.getLeaf(true).setViewState({ type: VIEW_TYPE, active: true });
  }
};

// ---- results sidebar (optional; the modal is the primary path) -----------------
class ResultsView extends ItemView {
  constructor(leaf, plugin) {
    super(leaf);
    this.plugin = plugin;
    this.results = [];
  }
  getViewType() {
    return VIEW_TYPE;
  }
  getDisplayText() {
    return "Vault AI Search";
  }
  getIcon() {
    return "sparkle";
  }
  async onOpen() {
    const c = this.containerEl.children[1];
    c.empty();
    // Fixed form on top, a results div below it: re-rendering must never wipe
    // the input the user is typing into.
    const form = c.createEl("form");
    form.style.display = "flex";
    form.style.gap = "4px";
    const input = form.createEl("input", { type: "search", placeholder: "Search your notes…" });
    input.style.flex = "1";
    form.createEl("button", { text: "Go" });
    this.out = c.createEl("div", { cls: "vs-results" });
    this.setStatus("Ask something.");
    form.onsubmit = async (e) => {
      e.preventDefault();
      const q = input.value.trim();
      if (!q) return;
      this.setStatus("Searching…");
      try {
        this.results = await this.plugin.search(q);
        this.renderResults();
      } catch (err) {
        this.setStatus(String(err.message || err));
      }
    };
  }
  setStatus(text) {
    if (this.out) this.out.empty().createEl("p", { text });
  }
  renderResults() {
    this.out.empty();
    if (!this.results.length) return this.setStatus("No results.");
    const ul = this.out.createEl("ul");
    this.results.forEach((r) => {
      const li = ul.createEl("li");
      li.createEl("a", { text: r.path + ":" + (r.line != null ? r.line : "?") }).onclick = () => this.plugin.openResult(r);
      li.createEl("div", { text: (r.snippet || "").replace(/\s+/g, " ").slice(0, 240) }).style.fontSize = "0.85em";
    });
  }
  async onClose() {}
}

// ---- settings ------------------------------------------------------------------
class VaultSearchSettingTab extends PluginSettingTab {
  constructor(app, plugin) {
    super(app, plugin);
    this.plugin = plugin;
  }
  display() {
    const { containerEl } = this;
    containerEl.empty();
    new Setting(containerEl)
      .setName("Server URL")
      .setDesc("The vault-search Traefik route (default: https://vault-search.hp). Must be reachable over the tailnet.")
      .addText((t) =>
        t.setPlaceholder("https://vault-search.hp").setValue(this.plugin.settings.baseUrl).onChange(async (v) => {
          this.plugin.settings.baseUrl = v;
          await this.plugin.saveSettings();
        })
      );
    new Setting(containerEl)
      .setName("Gate token")
      .setDesc("X-Vault-Token (sops: vault-search/token). Kept in this device's vault config, which Syncthing does not sync.")
      .addText((t) => {
        t.setPlaceholder("token").setValue(this.plugin.settings.token).onChange(async (v) => {
          this.plugin.settings.token = v;
          await this.plugin.saveSettings();
        });
        t.inputEl.type = "password";
      });
    new Setting(containerEl)
      .setName("Results")
      .setDesc("Top-k passages the server returns per query.")
      .addSlider((s) =>
        s.setLimits(3, 20, 1).setValue(this.plugin.settings.topK).setDynamicTooltip().onChange(async (v) => {
          this.plugin.settings.topK = v;
          await this.plugin.saveSettings();
        })
      );
    new Setting(containerEl)
      .setName("Open results in a split")
      .setDesc("Open the found note beside the current one instead of replacing it.")
      .addToggle((t) => t.setValue(this.plugin.settings.openSide).onChange(async (v) => {
        this.plugin.settings.openSide = v;
        await this.plugin.saveSettings();
      }));
  }
}
