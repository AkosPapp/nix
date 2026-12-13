let menu;

async function runSearch() {
  const win = Zotero.getMainWindow();
  const prompt = Services.prompt;
  const query = { value: '' };
  if (!prompt.prompt(win, 'Zotero AI Search', 'Search papers by meaning:', query, null, {}) || !query.value.trim()) return;
  const endpoint = (await IOUtils.readUTF8('/etc/zotero-ai-search-url')).trim();
  const tokenPath = (await IOUtils.readUTF8('/etc/zotero-ai-search-token-path')).trim();
  const token = (await IOUtils.readUTF8(tokenPath)).trim();
  const response = await Zotero.HTTP.request('POST', endpoint, {
    headers: { 'Content-Type': 'application/json', 'X-Vault-Token': token },
    body: JSON.stringify({ q: query.value.trim(), k: 16 }),
    responseType: 'json',
    timeout: 60000,
  });
  const data = response.response;
  if (data.error) throw new Error(data.error);
  const hits = [];
  for (const result of data.results) {
    const match = /^zotero:(\d+)\/([A-Z0-9]{8})(?:\/|$)/.exec(result.path);
    if (!match) continue;
    const item = await Zotero.Items.getByLibraryAndKeyAsync(Number(match[1]), match[2]);
    if (item) hits.push({ item, result });
  }
  if (!hits.length) {
    prompt.alert(win, 'Zotero AI Search', 'No results in the local library.');
    return;
  }
  const labels = hits.map(({ item, result }) => {
    const where = result.line ? ` · p. ${result.line}` : '';
    return `${item.getDisplayTitle()}${where} · ${Math.round(result.score * 100)}% — ${result.snippet.replace(/\s+/g, ' ').slice(0, 150)}`;
  });
  const selection = { value: 0 };
  if (prompt.select(win, 'Zotero AI Search', 'Select a result to open its library item:', labels, selection)) {
    await win.ZoteroPane.selectItem(hits[selection.value].item.id);
  }
}

function startup({ id }) {
  menu = Zotero.MenuManager.registerMenu({
    menuID: 'fleet-zotero-ai-search', pluginID: id, target: 'main/menubar/tools',
    menus: [{
      menuType: 'menuitem',
      l10nID: 'fleet-zotero-ai-search',
      onCommand() {
        runSearch().catch(error => Services.prompt.alert(Zotero.getMainWindow(), 'Zotero AI Search', String(error.message)));
      },
    }],
  });
}

function shutdown() {
  if (menu) Zotero.MenuManager.unregisterMenu(menu);
}
