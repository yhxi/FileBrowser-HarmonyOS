import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { LengthMetrics } from '@kit.ArkUI';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import { ApiError, DEFAULT_SOURCE, FileItem, FileService, TransferControl, childPath, parentPath } from '../services/FileService';
import { UpdatePackage, UpdateService } from '../services/UpdateService';
import { Breadcrumb, FILE_TYPES, breadcrumbs, displayFiles, fileType, isArchive } from '../services/Library';
import { SavedLogin, clearLogin, readLogin, writeLogin } from '../services/LoginVault';

const INK = '#132943';
const MUTED = '#52677E';
const BLUE = '#0866C2';
const PALE_BLUE = '#E6F1FF';
const PAPER = '#F5F8FD';
const LINE = '#DFE8F4';
const WHITE = '#FFFFFF';

function sizeLabel(bytes: number): string {
  if (bytes < 1024) {
    return bytes + ' B';
  }
  if (bytes < 1024 * 1024) {
    return (bytes / 1024).toFixed(1) + ' KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return (bytes / (1024 * 1024)).toFixed(1) + ' MB';
  }
  return (bytes / (1024 * 1024 * 1024)).toFixed(1) + ' GB';
}

function isText(item: FileItem): boolean {
  return item.mime.startsWith('text/') ||
    /\.(txt|md|csv|json|ya?ml|xml|toml|ini|log|js|ts|py|sh|css|html)$/i.test(item.name);
}

interface HistoryRow {
  id: number;
  label: string;
  detail: string;
  finished: boolean;
  date?: string;
  retry?: FileItem[];
}

interface LocalLibrary {
  favorites: FileItem[];
  recent: FileItem[];
  history: HistoryRow[];
  grid: boolean;
  sort: string;
  reversed: boolean;
}

interface ServerSettings {
  origin: string;
  source: string;
}

@Entry
@Component
struct Index {
  private service: FileService = new FileService();
  private transfer?: TransferControl;
  private loadVersion: number = 0;
  private sequence: number = 0;
  private clipboard: FileItem[] = [];
  private clipboardAction: string = 'copy';
  private active?: FileItem;
  private overwriteUri: string = '';
  private overwritePath: string = '';
  private previewPath: string = '';
  private pendingDelete: FileItem[] = [];
  private settings?: preferences.Preferences;
  private updater?: UpdateService;
  private libraryKey: string = '';
  private archiveItems: FileItem[] = [];
  private editorOriginal: string = '';

  @State ready: boolean = false;
  @State busy: boolean = false;
  @State path: string = '/';
  @State files: FileItem[] = [];
  @State selection: string[] = [];
  @State filter: string = '';
  @State sort: string = '名称';
  @State tab: string = 'files';
  @State status: string = '';
  @State username: string = '';
  @State password: string = '';
  @State otp: string = '';
  @State sheet: string = '';
  @State field: string = '';
  @State title: string = '';
  @State preview: string = '';
  @State previewUri: string = '';
  @State clipboardCount: number = 0;
  @State transferLabel: string = '';
  @State fraction: number = 0;
  @State history: HistoryRow[] = [];
  @State serverOrigin: string = '';
  @State serverSource: string = DEFAULT_SOURCE;
  @State addressInput: string = '';
  @State sourceInput: string = DEFAULT_SOURCE;
  @State settingsError: string = '';
  @State installedVersion: string = '';
  @State pendingUpdate?: UpdatePackage = undefined;
  @State offeredUpdate?: UpdatePackage = undefined;
  @State updateBusy: boolean = false;
  @State updateNote: string = '';
  @State library: string = 'folder';
  @State favorites: FileItem[] = [];
  @State recent: FileItem[] = [];
  @State results: FileItem[] = [];
  @State searched: string = '';
  @State kind: string = '全部';
  @State grid: boolean = false;
  @State reversed: boolean = false;
  @State refreshing: boolean = false;
  @State editorReady: boolean = false;
  @State editorBusy: boolean = false;
  @State editorText: string = '';
  @State editorNote: string = '';
  @State previewTextReady: boolean = false;
  @State rememberLogin: boolean = true;

  aboutToAppear(): void {
    this.initialize();
  }

  private async initialize(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const store = await preferences.getPreferences(context, { name: 'file-space' });
      this.settings = store;
      const saved = store.getSync('server-settings', '') as string;
      if (saved) {
        const server = JSON.parse(saved) as ServerSettings;
        this.serverOrigin = server.origin;
        this.serverSource = server.source;
        this.service.configure(server.origin, server.source);
        this.resumeLogin();
      }
      this.updater = new UpdateService(context, store);
      this.installedVersion = this.updater.installedVersion;
      this.pendingUpdate = await this.updater.restore();
      if (!this.pendingUpdate) {
        this.checkUpdate(true);
      }
    } catch {
      this.status = '无法读取应用设置，请重新打开应用。';
    }
  }

  private showServer(): void {
    this.addressInput = this.serverOrigin;
    this.sourceInput = this.serverSource;
    this.settingsError = '';
    this.title = '服务器设置';
    this.sheet = 'server';
  }

  private async resumeLogin(): Promise<void> {
    this.busy = true;
    try {
      const saved = await readLogin(this.serverOrigin);
      if (!saved) {
        this.restoreLibrary('');
        await this.load('/', true);
        return;
      }
      this.username = saved.username;
      this.rememberLogin = true;
      this.restoreLibrary(saved.username);
      if (saved.session) {
        this.service.resumeSession(saved.session);
        try {
          await this.service.renewSession();
          await this.load('/');
          if (this.ready) {
            saved.session = this.service.session();
            await writeLogin(saved).catch(() => {});
            return;
          }
        } catch (error) {
          if (!(error instanceof ApiError) || (error.status !== 401 && error.status !== 403)) {
            throw error as Error;
          }
        }
      }
      this.service.resumeSession('');
      this.password = saved.password;
      if (saved.otpRequired) {
        this.status = '会话已过期，请填写双重验证码。';
      } else {
        this.busy = false;
        await this.signIn();
      }
    } catch (error) {
      this.status = this.explain(error as Error);
    } finally {
      this.busy = false;
    }
  }

  private async saveServer(): Promise<void> {
    const origin = this.addressInput.trim().replace(/\/+$/, '');
    const source = this.sourceInput.trim();
    if (!/^https?:\/\/(?:\[[0-9a-f:]+\]|[a-z0-9.-]+)(?::[0-9]{1,5})?$/i.test(origin)) {
      this.settingsError = '请输入完整的服务器地址，例如 http://服务器地址:3923。';
      return;
    }
    if (!source || source.includes('/')) {
      this.settingsError = '请输入文件服务上的目录来源名称。';
      return;
    }
    if (this.transfer || this.busy || this.editorBusy || !this.settings) {
      this.settingsError = '请等待当前操作结束后再保存。';
      return;
    }
    const config: ServerSettings = { origin: origin, source: source };
    try {
      this.settings.putSync('server-settings', JSON.stringify(config));
      await this.settings.flush();
    } catch {
      this.settingsError = '无法保存服务器设置，请重试。';
      return;
    }
    this.serverOrigin = origin;
    this.serverSource = source;
    this.service.configure(origin, source);
    this.ready = false;
    this.files = [];
    this.selection = [];
    this.clipboard = [];
    this.clipboardCount = 0;
    this.useLibrary('folder');
    this.password = '';
    this.otp = '';
    this.tab = 'files';
    this.closeSheet();
    await this.resumeLogin();
  }

  private showUpdates(): void {
    this.title = '版本更新';
    this.sheet = 'updates';
  }

  private async checkUpdate(silent: boolean = false): Promise<void> {
    if (!this.updater || this.updateBusy || this.pendingUpdate) {
      return;
    }
    this.updateBusy = true;
    this.updateNote = '';
    try {
      this.offeredUpdate = await this.updater.check();
      if (!this.offeredUpdate && !silent) {
        this.updateNote = '已是最新版本。';
      }
    } catch (error) {
      if (!silent || this.sheet === 'updates') {
        this.updateNote = (error as Error).message || '无法连接 GitHub，请稍后重试。';
      }
    } finally {
      this.updateBusy = false;
    }
  }

  private async downloadUpdate(): Promise<void> {
    const update = this.offeredUpdate;
    if (!this.updater || !update || this.updateBusy || this.pendingUpdate) {
      return;
    }
    this.updateBusy = true;
    this.updateNote = '正在下载并校验更新包…';
    try {
      await this.updater.download(update);
      this.pendingUpdate = update;
      this.offeredUpdate = undefined;
      this.updateNote = '';
    } catch (error) {
      this.updateNote = (error as Error).message || '更新下载失败，请重试。';
    } finally {
      this.updateBusy = false;
    }
  }

  private async openUpdate(): Promise<void> {
    if (!this.updater || !this.pendingUpdate) {
      return;
    }
    this.showUpdates();
    this.updateNote = '';
    try {
      await this.updater.open(this.pendingUpdate);
    } catch {
      this.updateNote = '系统未能打开此文件。可以先保存到文件，再从签名工具中选取。';
    }
  }

  private async exportUpdate(): Promise<void> {
    if (!this.updater || !this.pendingUpdate || this.updateBusy) {
      return;
    }
    this.updateBusy = true;
    try {
      if (await this.updater.exportPackage(this.pendingUpdate)) {
        this.updateNote = '已保存到所选位置。';
      }
    } catch {
      this.updateNote = '保存失败，请选择其他位置重试。';
    } finally {
      this.updateBusy = false;
    }
  }

  onBackPress(): boolean {
    if (this.sheet) {
      this.closeSheet();
      return true;
    }
    if (this.tab !== 'files') {
      this.tab = 'files';
      return true;
    }
    if (this.selection.length > 0) {
      this.selection = [];
      return true;
    }
    if (this.library !== 'folder') {
      this.useLibrary('folder');
      return true;
    }
    if (this.ready && this.path !== '/') {
      this.load(parentPath(this.path));
      return true;
    }
    return false;
  }

  private explain(error: Error): string {
    return error.message || '无法连接文件服务，请检查手机上的 Tailscale 连接。';
  }

  private restoreLibrary(user: string): void {
    this.libraryKey = 'library:' + JSON.stringify([this.serverOrigin, this.serverSource, user]);
    this.favorites = [];
    this.recent = [];
    this.history = [];
    this.grid = false;
    this.sort = '名称';
    this.reversed = false;
    try {
      const saved = this.settings?.getSync(this.libraryKey, '') as string;
      if (saved) {
        const data = JSON.parse(saved) as LocalLibrary;
        this.favorites = data.favorites ?? [];
        this.recent = data.recent ?? [];
        this.history = data.history ?? [];
        this.grid = data.grid ?? false;
        this.sort = data.sort ?? '名称';
        this.reversed = data.reversed ?? false;
        this.sequence = Math.max(this.sequence, this.history[0]?.id ?? 0);
      }
    } catch {
      this.status = '无法读取本机收藏和记录。';
    }
  }

  private saveLibrary(): void {
    const store = this.settings;
    if (!store || !this.libraryKey) {
      return;
    }
    const data: LocalLibrary = {
      favorites: this.favorites, recent: this.recent, history: this.history,
      grid: this.grid, sort: this.sort, reversed: this.reversed
    };
    try {
      store.putSync(this.libraryKey, JSON.stringify(data));
      store.flush().catch(() => { this.status = '无法保存本机记录。'; });
    } catch {
      this.status = '无法保存本机记录。';
    }
  }

  private useLibrary(mode: string): void {
    if (mode !== 'search' && this.library !== mode) {
      if (this.library === 'search') {
        this.loadVersion++;
        this.busy = false;
      }
      this.filter = '';
    }
    this.library = mode;
    this.selection = [];
    this.kind = '全部';
  }

  private itemsInView(): FileItem[] {
    switch (this.library) {
      case 'favorites': return this.favorites;
      case 'recent': return this.recent;
      case 'search': return this.results;
      default: return this.files;
    }
  }

  private async searchEverywhere(value: string): Promise<void> {
    const term = value.trim();
    if (!term) {
      this.status = '请输入要搜索的文件名。';
      return;
    }
    this.useLibrary('search');
    this.filter = term;
    this.searched = term;
    this.results = [];
    this.busy = true;
    this.status = '';
    const version = ++this.loadVersion;
    try {
      const matches = await this.service.search(term);
      if (version === this.loadVersion) {
        this.results = matches;
      }
    } catch (error) {
      if (version === this.loadVersion) {
        this.status = this.explain(error as Error);
      }
    } finally {
      if (version === this.loadVersion) {
        this.busy = false;
      }
    }
  }

  private async refreshView(): Promise<void> {
    if (this.busy || this.editorBusy) {
      this.refreshing = false;
      return;
    }
    try {
      if (this.library === 'search') {
        await this.searchEverywhere(this.searched);
      } else if (this.library === 'folder') {
        await this.load(this.path);
      } else {
        const mode = this.library;
        const groups = new Map<string, FileItem[]>();
        const current = this.itemsInView();
        const key = this.libraryKey;
        for (const item of current) {
          const parent = parentPath(item.path);
          if (!groups.has(parent)) {
            try {
              groups.set(parent, await this.service.list(parent));
            } catch (error) {
              if (error instanceof ApiError && error.status === 404) {
                groups.set(parent, []);
              } else {
                this.status = this.explain(error as Error);
                return;
              }
            }
          }
        }
        if (key !== this.libraryKey || current !== this.itemsInView()) {
          return;
        }
        const refreshed: FileItem[] = [];
        for (const item of current) {
          const latest = groups.get(parentPath(item.path))?.find((candidate: FileItem) => candidate.path === item.path);
          if (latest) {
            refreshed.push(latest);
          }
        }
        if (mode === 'favorites') {
          this.favorites = refreshed;
        } else {
          this.recent = refreshed;
        }
        this.selection = [];
        this.saveLibrary();
      }
    } finally {
      this.refreshing = false;
    }
  }

  private favorite(item: FileItem): void {
    if (this.favorites.some((other: FileItem): boolean => other.path === item.path)) {
      this.favorites = this.favorites.filter((other: FileItem): boolean => other.path !== item.path);
      this.status = '已取消收藏。';
    } else {
      this.favorites = [item, ...this.favorites].slice(0, 150);
      this.status = '已收藏 ' + item.name;
    }
    this.saveLibrary();
    this.closeSheet();
  }

  private remember(item: FileItem): void {
    this.recent = [item, ...this.recent.filter((other: FileItem): boolean => other.path !== item.path)].slice(0, 60);
    this.saveLibrary();
  }

  private forget(item: FileItem): void {
    this.favorites = this.favorites.filter((other: FileItem): boolean =>
      other.path !== item.path && !(item.directory && other.path.startsWith(item.path)));
    this.recent = this.recent.filter((other: FileItem): boolean =>
      other.path !== item.path && !(item.directory && other.path.startsWith(item.path)));
    this.saveLibrary();
  }

  private relocateLocal(item: FileItem, newPath: string): void {
    const remap = (other: FileItem): FileItem => {
      if (other.path === item.path || (item.directory && other.path.startsWith(item.path))) {
        const path = newPath + other.path.slice(item.path.length);
        const name = path.replace(/\/+$/, '').split('/').pop() ?? other.name;
        return { name: name, path: path, directory: other.directory,
          size: other.size, modified: other.modified, mime: other.mime };
      }
      return other;
    };
    this.favorites = this.favorites.map(remap);
    this.recent = this.recent.map(remap);
    this.saveLibrary();
  }

  private async load(path: string, probing: boolean = false): Promise<void> {
    const version = ++this.loadVersion;
    this.busy = true;
    this.status = '';
    try {
      const result = await this.service.list(path);
      if (version !== this.loadVersion) {
        return;
      }
      if (this.path !== path) {
        this.filter = '';
      }
      this.path = path;
      this.files = result;
      this.library = 'folder';
      this.selection = [];
      this.ready = true;
    } catch (error) {
      if (version !== this.loadVersion) {
        return;
      }
      if (error instanceof ApiError && error.status === 401) {
        const shouldResume = this.ready && this.rememberLogin && !probing;
        this.ready = false;
        this.password = '';
        this.otp = '';
        this.status = probing ? '' : '请登录后继续。';
        if (shouldResume) {
          this.busy = false;
          await this.resumeLogin();
        }
      } else if (probing && error instanceof ApiError && error.status === 403) {
        this.status = '';
      } else {
        this.status = probing ? '无法连接文件服务，请检查手机上的 Tailscale 连接。' : this.explain(error as Error);
      }
    } finally {
      if (version === this.loadVersion) {
        this.busy = false;
      }
    }
  }

  private async signIn(): Promise<void> {
    if (!this.serverOrigin || !this.username.trim() || !this.password || this.busy) {
      return;
    }
    this.busy = true;
    this.status = '';
    try {
      const user = this.username.trim();
      const secret = this.password;
      const otp = this.otp.trim();
      const remember = this.rememberLogin;
      await this.service.login(user, secret, otp);
      this.restoreLibrary(user);
      this.password = '';
      this.otp = '';
      await this.load('/');
      if (this.ready) {
        try {
          if (remember) {
            const saved: SavedLogin = {
              origin: this.serverOrigin, username: user, password: secret, session: this.service.session(),
              otpRequired: !!otp
            };
            await writeLogin(saved);
          } else {
            await clearLogin();
          }
        } catch {
          this.status = '登录成功，但无法更新本机记住的登录信息。';
        }
      }
    } catch (error) {
      this.status = this.explain(error as Error);
    } finally {
      this.busy = false;
    }
  }

  private async signOut(): Promise<void> {
    if (this.transfer || this.busy || this.editorBusy) {
      this.status = '请等待当前操作结束。';
      return;
    }
    try {
      await clearLogin();
    } catch {
      this.status = '无法移除本机保存的登录，请稍后重试。';
      this.closeSheet();
      return;
    }
    try {
      await this.service.logout();
    } catch {
      // The local session is cleared even if the server is offline.
    }
    this.loadVersion++;
    this.ready = false;
    this.files = [];
    this.selection = [];
    this.clipboard = [];
    this.clipboardCount = 0;
    this.history = [];
    this.favorites = [];
    this.recent = [];
    this.results = [];
    this.libraryKey = '';
    this.useLibrary('folder');
    this.path = '/';
    this.filter = '';
    this.status = '';
    this.tab = 'files';
    this.closeSheet();
  }

  private visible(): FileItem[] {
    const term = this.library === 'search' && this.filter.trim() === this.searched ? '' : this.filter;
    return displayFiles(this.itemsInView(), term, this.kind,
      this.library === 'recent' ? '访问顺序' : this.sort, this.reversed);
  }

  private toggle(item: FileItem): void {
    this.selection = this.selection.includes(item.path) ?
      this.selection.filter((path: string): boolean => path !== item.path) : [...this.selection, item.path];
  }

  private chosen(): FileItem[] {
    return this.itemsInView().filter((item: FileItem): boolean => this.selection.includes(item.path));
  }

  private openItem(item: FileItem): void {
    if (this.selection.length) {
      this.toggle(item);
    } else if (item.directory) {
      this.remember(item);
      this.load(item.path);
    } else {
      this.remember(item);
      this.showDetails(item);
    }
  }

  private showDetails(item: FileItem): void {
    if (this.selection.length) {
      this.toggle(item);
      return;
    }
    this.active = item;
    this.title = item.name;
    this.sheet = 'details';
  }

  private closeSheet(): void {
    if (this.editorBusy) {
      return;
    }
    if (this.sheet === 'editor' && this.editorText !== this.editorOriginal) {
      this.sheet = 'discard-edit';
      return;
    }
    if (this.sheet === 'discard-edit') {
      this.sheet = 'editor';
      return;
    }
    this.sheet = '';
    this.preview = '';
    if (this.previewPath) {
      fs.unlink(this.previewPath).catch(() => {});
      this.previewPath = '';
      this.previewUri = '';
    }
  }

  private showAdd(): void {
    this.title = '新增';
    this.sheet = 'add';
  }

  private showForm(kind: string, title: string, value: string = ''): void {
    this.field = value;
    this.title = title;
    this.sheet = kind;
    this.status = '';
  }

  private showArchive(items: FileItem[]): void {
    if (!items.length) {
      return;
    }
    this.archiveItems = items;
    this.showForm('archive', '压缩为 ZIP', items.length === 1 ?
      items[0].name + '.zip' : '新建压缩包.zip');
  }

  private async applyArchive(): Promise<void> {
    const name = this.field.trim();
    if (!name || name === '.' || name === '..' || /[\/\\\u0000-\u001f]/.test(name)) {
      this.status = '请输入有效的名称。';
      return;
    }
    if (this.editorBusy) {
      return;
    }
    const extract = this.sheet === 'extract';
    const item = this.active;
    const folder = extract && item ? parentPath(item.path) : this.path;
    const target = extract || /\.zip$/i.test(name) ? name : name + '.zip';
    this.editorBusy = true;
    this.status = '';
    try {
      const existing = await this.service.list(folder);
      if (existing.some((entry: FileItem): boolean => entry.name === target)) {
        this.status = '目标位置已有同名文件或文件夹。';
        return;
      }
      if (extract && item) {
        await this.service.extract(item, childPath(folder, target, true));
      } else {
        await this.service.archive(this.archiveItems, childPath(folder, target));
      }
      this.editorBusy = false;
      this.closeSheet();
      await this.load(folder);
      this.status = (extract ? '已解压到 ' : '已创建 ') + target;
    } catch (error) {
      this.status = this.explain(error as Error);
    } finally {
      this.editorBusy = false;
    }
  }

  private beginEdit(item: FileItem): void {
    if (!this.previewTextReady) {
      return;
    }
    this.active = item;
    this.editorText = this.editorOriginal;
    this.editorNote = '';
    this.editorReady = true;
    this.sheet = 'editor';
  }

  private async saveEdit(): Promise<void> {
    const item = this.active;
    if (!item || !this.editorReady || this.editorBusy) {
      return;
    }
    const value = this.editorText;
    this.editorBusy = true;
    this.editorNote = '';
    try {
      if (await this.service.previewText(item) !== this.editorOriginal) {
        this.editorNote = '服务器中的文件已更改。请复制你的修改，再重新打开文件。';
        return;
      }
      await this.service.saveText(item, value);
      this.editorOriginal = value;
      this.preview = value || '空文件';
      this.sheet = 'preview';
      this.status = '文本已保存。';
    } catch (error) {
      this.editorNote = this.explain(error as Error);
    } finally {
      this.editorBusy = false;
    }
  }

  private async applyName(): Promise<void> {
    const name = this.field.trim();
    if (!name || name === '.' || name === '..' || /[\/\\\u0000-\u001f]/.test(name)) {
      this.status = '请输入有效的名称。';
      return;
    }
    const mode = this.sheet;
    const active = this.active;
    const folder = this.path;
    this.closeSheet();
    try {
      if (mode === 'new') {
        await this.service.createFolder(childPath(folder, name, true));
      } else if (active && name !== active.name) {
        const newPath = childPath(parentPath(active.path), name, active.directory);
        await this.service.move([active], [newPath], 'rename');
        this.relocateLocal(active, newPath);
      }
      await this.load(folder);
    } catch (error) {
      this.status = this.explain(error as Error);
    }
  }

  private askDelete(items: FileItem[]): void {
    this.pendingDelete = items;
    this.title = items.length === 1 ? '删除“' + items[0].name + '”？' : '删除 ' + items.length + ' 项？';
    this.sheet = 'delete';
  }

  private async remove(): Promise<void> {
    const items = this.pendingDelete;
    const folder = this.path;
    this.closeSheet();
    let failures = 0;
    let reason = '';
    for (const item of items) {
      try {
        await this.service.remove(item);
        this.forget(item);
      } catch (error) {
        failures++;
        reason = this.explain(error as Error);
      }
    }
    await this.load(folder);
    this.status = failures ? failures + ' 项删除失败。' + reason : '已删除 ' + items.length + ' 项。';
  }

  private stage(items: FileItem[], action: string): void {
    this.clipboard = items;
    this.clipboardCount = items.length;
    this.clipboardAction = action;
    this.selection = [];
    this.closeSheet();
    this.status = '';
  }

  private async paste(): Promise<void> {
    const items = this.clipboard;
    if (!items.length) {
      return;
    }
    const folder = this.path;
    const targets = items.map((item: FileItem): string => childPath(folder, item.name, item.directory));
    if (items.some((item: FileItem, index: number): boolean =>
      item.path === targets[index] || (item.directory && folder.startsWith(item.path)))) {
      this.status = '请选择不同的文件夹作为目标。';
      return;
    }
    try {
      await this.service.move(items, targets, this.clipboardAction);
      if (this.clipboardAction === 'move') {
        items.forEach((item: FileItem, index: number) => { this.relocateLocal(item, targets[index]); });
      }
      this.clipboard = [];
      this.clipboardCount = 0;
      await this.load(folder);
      this.status = '已处理 ' + items.length + ' 项。';
    } catch (error) {
      await this.load(folder);
      this.status = this.explain(error as Error);
    }
  }

  private makePicker(): picker.DocumentViewPicker {
    return new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  private async selectUploads(): Promise<void> {
    if (this.transfer) {
      return;
    }
    this.closeSheet();
    const folder = this.path;
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 100;
      const uris = await this.makePicker().select(options);
      if (uris.length) {
        await this.uploadFiles(uris, folder);
      }
    } catch (error) {
      this.status = this.explain(error as Error);
    }
  }

  private beginTransfer(label: string): TransferControl {
    const control = new TransferControl();
    this.transfer = control;
    this.transferLabel = label;
    this.fraction = 0;
    this.status = '';
    return control;
  }

  private finishTransfer(label: string, detail: string, finished: boolean, retry?: FileItem[]): void {
    const row: HistoryRow = {
      id: ++this.sequence, label: label, detail: detail, finished: finished, retry: retry,
      date: new Date().toLocaleString('zh-CN')
    };
    this.history = [row, ...this.history].slice(0, 60);
    this.saveLibrary();
    this.transfer = undefined;
    this.transferLabel = '';
    this.fraction = 0;
  }

  private async uploadFiles(uris: string[], folder: string): Promise<void> {
    const label = '上传 ' + uris.length + ' 项';
    const control = this.beginTransfer(label);
    let succeeded = 0;
    let failed = 0;
    let reason = '';
    for (let index = 0; index < uris.length && !control.cancelled; index++) {
      const uri = uris[index];
      const name = new fileUri.FileUri(uri).name;
      const destination = childPath(folder, name);
      this.transferLabel = '上传 · ' + name;
      try {
        await this.service.upload(uri, destination, false, control, (fraction: number) => {
          this.fraction = (index + fraction) / uris.length;
        });
        succeeded++;
      } catch (error) {
        if (control.cancelled) {
          break;
        }
        failed++;
        reason = this.explain(error as Error);
        if (uris.length === 1 && error instanceof ApiError && error.status === 409) {
          this.overwriteUri = uri;
          this.overwritePath = destination;
          this.title = '覆盖“' + name + '”？';
          this.sheet = 'overwrite';
        }
      }
    }
    if (folder === this.path && succeeded) {
      await this.load(folder);
    }
    const detail = control.cancelled ? '已取消，已上传 ' + succeeded + ' 项。' :
      (failed ? '已上传 ' + succeeded + ' 项，失败 ' + failed + ' 项。' + reason : '已上传 ' + succeeded + ' 项。');
    this.finishTransfer(label, detail, !failed && !control.cancelled);
    this.status = detail;
  }

  private async overwrite(): Promise<void> {
    this.closeSheet();
    const name = new fileUri.FileUri(this.overwriteUri).name;
    const label = '上传 · ' + name;
    const control = this.beginTransfer(label);
    try {
      await this.service.upload(this.overwriteUri, this.overwritePath, true, control,
        (progress: number) => { this.fraction = progress; });
      await this.load(this.path);
      this.finishTransfer(label, '已覆盖并上传。', true);
      this.status = '已覆盖并上传。';
    } catch (error) {
      const detail = control.cancelled ? '已取消上传。' : this.explain(error as Error);
      this.finishTransfer(label, detail, false);
      this.status = detail;
    } finally {
      this.overwriteUri = '';
      this.overwritePath = '';
    }
  }

  private temporary(): string {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    return context.cacheDir + '/transfer-' + Date.now() + '-' + (++this.sequence);
  }

  private async download(items: FileItem[]): Promise<void> {
    if (!items.length || this.transfer) {
      return;
    }
    this.closeSheet();
    const archive = items.length > 1 || items[0].directory;
    const name = items.length > 1 ? '文件空间.zip' : items[0].name + (archive ? '.zip' : '');
    const label = '下载 · ' + name;
    const control = this.beginTransfer(label);
    const temp = this.temporary();
    try {
      await this.service.download(items, temp, control, (progress: number) => { this.fraction = progress; });
      this.transferLabel = '选择保存位置';
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [name];
      const targets = await this.makePicker().save(options);
      control.check();
      if (!targets.length) {
        this.finishTransfer(label, '已取消保存。', false);
        return;
      }
      const destination = await fs.open(targets[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        await fs.copyFile(temp, destination.fd);
      } finally {
        await fs.close(destination);
      }
      this.finishTransfer(label, '已保存到所选位置。', true);
      this.status = '已保存 ' + name;
      this.selection = [];
    } catch (error) {
      const detail = control.cancelled ? '已取消下载。' : this.explain(error as Error);
      this.finishTransfer(label, detail, false, control.cancelled ? undefined : items.slice(0, 120));
      this.status = detail;
    } finally {
      await fs.unlink(temp).catch(() => {});
    }
  }

  private async showPreview(item: FileItem): Promise<void> {
    if (this.transfer) {
      return;
    }
    this.preview = '正在加载…';
    this.previewTextReady = false;
    this.sheet = 'preview';
    if (isText(item)) {
      try {
        const content = await this.service.previewText(item);
        if (this.sheet === 'preview' && this.active?.path === item.path) {
          this.preview = content || '空文件';
          this.editorOriginal = content;
          this.previewTextReady = true;
        }
      } catch (error) {
        this.preview = this.explain(error as Error);
      }
      return;
    }
    const temp = this.temporary() + '.' + (item.name.match(/\.(png|jpe?g|gif|webp|bmp)$/i)?.[1] ?? 'jpg');
    const control = this.beginTransfer('预览 · ' + item.name);
    try {
      await this.service.download([item], temp, control, (progress: number) => { this.fraction = progress; });
      if (this.sheet === 'preview' && this.active?.path === item.path) {
        this.previewPath = temp;
        this.previewUri = fileUri.getUriFromPath(temp);
      } else {
        await fs.unlink(temp).catch(() => {});
      }
    } catch (error) {
      this.preview = control.cancelled ? '已取消。' : this.explain(error as Error);
      await fs.unlink(temp).catch(() => {});
    } finally {
      this.transfer = undefined;
      this.transferLabel = '';
    }
  }

  private fileMark(item: FileItem): string {
    if (item.directory) {
      return 'DIR';
    }
    const split = item.name.lastIndexOf('.');
    return split > 0 ? item.name.slice(split + 1).toUpperCase().slice(0, 4) : 'FILE';
  }

  @Builder
  action(text: string, run: () => void, primary: boolean = false) {
    Button(text).type(ButtonType.Normal).fontSize(14).fontWeight(FontWeight.Medium)
      .fontColor(primary ? WHITE : BLUE).backgroundColor(primary ? BLUE : PALE_BLUE)
      .borderRadius(13).height(44).padding({ left: 14, right: 14 }).onClick(run)
  }

  @Builder
  loginScreen() {
    Scroll() {
      Column({ space: 15 }) {
        Text('文件空间').fontSize(39).fontWeight(FontWeight.Bold).fontColor(WHITE)
          .width('100%').padding({ left: 24, top: 38, bottom: 38 })
          .backgroundColor(BLUE).borderRadius(25)
        Text('登录文件服务').fontSize(25).fontWeight(FontWeight.Bold).fontColor(INK).width('100%')
          .margin({ top: 20 })
        Row({ space: 8 }) {
          Text(this.serverOrigin || '尚未设置文件服务器').fontSize(14).fontColor(MUTED).layoutWeight(1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          this.action('服务器设置', () => { this.showServer(); })
        }.width('100%')
        TextInput({ placeholder: '用户名', text: this.username }).height(52).backgroundColor(WHITE)
          .fontColor(INK).onChange((value: string) => { this.username = value; })
        TextInput({ placeholder: '密码', text: this.password }).type(InputType.Password)
          .height(52).backgroundColor(WHITE).fontColor(INK).onChange((value: string) => { this.password = value; })
        TextInput({ placeholder: '双重验证码（如已启用）', text: this.otp }).type(InputType.Number)
          .height(52).backgroundColor(WHITE).fontColor(INK).onChange((value: string) => { this.otp = value; })
        Row() {
          Text('记住登录').fontColor(INK).fontSize(14).layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.rememberLogin }).selectedColor(BLUE)
            .accessibilityText('记住登录').onChange((value: boolean) => { this.rememberLogin = value; })
        }.width('100%').height(44)
        Button(this.busy ? '正在连接…' : '登录').width('100%').height(52).borderRadius(15)
          .backgroundColor(BLUE).enabled(!this.busy && !!this.serverOrigin && !!this.username.trim() && !!this.password)
          .onClick(() => { this.signIn(); })
        Row({ space: 8 }) {
          this.action(this.offeredUpdate ? '发现新版本' : '版本更新', () => { this.showUpdates(); })
          if (this.pendingUpdate) {
            this.action('打开', () => { this.openUpdate(); }, true)
          }
        }.width('100%')
        if (this.status) {
          Text(this.status).fontSize(14).fontColor('#8E3725').width('100%')
        }
      }.width('100%').constraintSize({ maxWidth: 500 }).padding({ left: 24, right: 24, top: 32, bottom: 24 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  heading() {
    Row({ space: 8 }) {
      Text(this.tab === 'transfers' ? '传输中心' : this.library === 'favorites' ? '收藏' :
        this.library === 'recent' ? '最近访问' : this.library === 'search' ? '全盘搜索' : '文件')
        .fontSize(26).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1)
      if (this.pendingUpdate) {
        this.action('打开更新包', () => { this.openUpdate(); }, true)
      } else if (this.offeredUpdate) {
        this.action('发现新版本', () => { this.showUpdates(); })
      }
      Button('···').fontSize(24).fontColor(INK).backgroundColor(WHITE).height(44).width(44).padding(0)
        .accessibilityText('账户和设置').onClick(() => {
        this.title = '账户';
        this.sheet = 'account';
      })
    }.width('100%').padding({ left: 20, right: 20, top: 12, bottom: 12 })
  }

  @Builder
  fileHeader() {
    Column({ space: 9 }) {
      Row({ space: 8 }) {
        TextInput({ placeholder: this.library === 'folder' ? '搜索当前目录' : '搜索文件', text: this.filter })
          .height(48).borderRadius(13).backgroundColor('#edf2f9').fontColor(INK).layoutWeight(1)
          .enterKeyType(EnterKeyType.Search).onChange((value: string) => { this.filter = value; })
          .onSubmit(() => { this.searchEverywhere(this.filter); })
        this.action('全盘搜索', () => { this.searchEverywhere(this.filter); })
      }.width('100%')
      if (this.library === 'folder') {
        Scroll() {
          Row({ space: 5 }) {
            ForEach(breadcrumbs(this.serverSource, this.path), (crumb: Breadcrumb) => {
              Button(crumb.name + (crumb.path === this.path ? '' : '  ›')).height(37).fontSize(13)
                .fontColor(crumb.path === this.path ? INK : BLUE).backgroundColor(WHITE)
                .padding({ left: 8, right: 8 }).onClick(() => { this.load(crumb.path); })
            }, (crumb: Breadcrumb): string => crumb.path)
          }
        }.width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
      }
      if (this.selection.length) {
        Row({ space: 7 }) {
          Text('已选 ' + this.selection.length + ' 项').fontColor(INK).fontSize(14).layoutWeight(1)
          this.action('下载', () => { this.download(this.chosen()); })
          this.action('更多', () => { this.title = '已选 ' + this.selection.length + ' 项'; this.sheet = 'batch'; })
          this.action('取消', () => { this.selection = []; })
        }.width('100%')
      } else {
        Row({ space: 7 }) {
          if (this.library !== 'recent') {
            Button(this.sort + ((this.sort === '名称') !== this.reversed ? ' ↑' : ' ↓')).height(41).fontSize(13)
              .backgroundColor(WHITE).fontColor(MUTED).padding({ left: 8, right: 8 })
              .onClick(() => { this.title = '排序'; this.sheet = 'sort'; })
          }
          Text(this.visible().length + (this.library === 'search' && this.results.length >= 120 ? '+ 项' : ' 项'))
            .fontColor(MUTED).fontSize(12).layoutWeight(1)
          this.action(this.kind === '全部' ? '筛选' : this.kind, () => { this.title = '文件类型'; this.sheet = 'type'; })
          Button(this.grid ? '☰' : '▦').height(44).width(41).padding(0).fontSize(21)
            .backgroundColor(WHITE).fontColor(BLUE).accessibilityText(this.grid ? '切换到列表' : '切换到网格')
            .onClick(() => { this.grid = !this.grid; this.saveLibrary(); })
        }.width('100%')
      }
      if (this.clipboardCount && this.library === 'folder') {
        Row({ space: 8 }) {
          Text('待' + (this.clipboardAction === 'move' ? '移动 ' : '复制 ') + this.clipboardCount + ' 项')
            .fontColor(INK).fontSize(14).layoutWeight(1)
          this.action('粘贴到此处', () => { this.paste(); }, true)
          this.action('取消', () => { this.clipboard = []; this.clipboardCount = 0; })
        }.width('100%')
      }
    }.width('100%').padding({ left: 18, right: 18, bottom: 10 })
  }

  @Builder
  fileIcon(item: FileItem) {
    if (item.directory) {
      Stack({ alignContent: Alignment.TopStart }) {
        Rect().width(23).height(10).radius(4).fill('#2D8ADB').position({ x: 4, y: 5 })
        Rect().width(39).height(27).radius(6).fill('#61B3F7').position({ x: 4, y: 12 })
      }.width(48).height(45).onClick(() => { this.openItem(item); })
    } else {
      Text(this.fileMark(item)).width(43).height(44).textAlign(TextAlign.Center)
        .fontSize(10).fontWeight(FontWeight.Bold).fontColor(BLUE)
        .backgroundColor(fileType(item) === '图片' ? '#E2F6EF' :
          fileType(item) === '压缩包' ? '#FFF1DB' : PALE_BLUE)
        .borderRadius(12).onClick(() => { this.openItem(item); })
    }
  }

  @Builder
  gridCard(item: FileItem) {
    Column({ space: 6 }) {
      Row() {
        this.fileIcon(item)
        Blank()
        Button(this.selection.includes(item.path) ? '●' : '○').fontSize(21).fontColor(BLUE)
          .width(40).height(42).padding(0).backgroundColor(Color.Transparent)
          .accessibilityText('选择 ' + item.name).onClick(() => { this.toggle(item); })
      }.width('100%')
      Text(item.name).fontSize(14).fontColor(INK).fontWeight(FontWeight.Medium)
        .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        .onClick(() => { this.openItem(item); })
      Row() {
        Text(item.directory ? '文件夹' : sizeLabel(item.size)).fontSize(12).fontColor(MUTED).layoutWeight(1)
        Button('···').height(37).width(37).padding(0).fontSize(19).fontColor(BLUE)
          .backgroundColor(Color.Transparent).accessibilityText(item.name + ' 的操作')
          .onClick(() => { this.showDetails(item); })
      }.width('100%')
    }.width('100%').height(132).padding({ left: 10, right: 8, top: 7, bottom: 6 })
      .backgroundColor(this.selection.includes(item.path) ? PALE_BLUE : '#F4F8FD').borderRadius(15)
  }

  @Builder
  fileRow(item: FileItem) {
    Row({ space: 12 }) {
      this.fileIcon(item)
      Column({ space: 5 }) {
        Text(item.name).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        Text(this.library !== 'folder' ? parentPath(item.path) : (item.directory ? '文件夹' : sizeLabel(item.size)) +
          (item.modified ? '  ·  ' + item.modified.slice(0, 10) : ''))
          .fontSize(12).fontColor(MUTED).maxLines(1).width('100%')
      }.layoutWeight(1).onClick(() => { this.openItem(item); })
        .gesture(LongPressGesture().onAction(() => { this.toggle(item); }))
      Button('···').fontSize(20).fontColor(BLUE)
        .width(38).height(42).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText(item.name + ' 的操作')
        .onClick(() => { this.showDetails(item); })
      Button(this.selection.includes(item.path) ? '●' : '○').fontSize(21).fontColor(BLUE)
        .width(36).height(42).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText((this.selection.includes(item.path) ? '取消选择 ' : '选择 ') + item.name)
        .onClick(() => { this.toggle(item); })
    }.width('100%').padding({ left: 12, right: 4, top: 9, bottom: 9 })
      .backgroundColor(this.selection.includes(item.path) ? PALE_BLUE : WHITE)
  }

  @Builder
  fileScreen() {
    Column() {
      this.fileHeader()
      if (this.busy) {
        LoadingProgress().width(32).height(32).color(BLUE).margin({ top: 18 })
      } else if (!this.visible().length) {
        Text(this.filter || this.kind !== '全部' ? '没有匹配的文件' :
          this.library === 'favorites' ? '还没有收藏的文件' : this.library === 'recent' ?
          '还没有访问记录' : '此文件夹为空').fontColor(MUTED).fontSize(15)
          .margin({ top: 32, bottom: 20 })
      }
      Stack({ alignContent: Alignment.BottomEnd }) {
        Refresh({ refreshing: $$this.refreshing }) {
          if (this.grid) {
            Grid() {
              ForEach(this.visible(), (item: FileItem) => {
                GridItem() { this.gridCard(item) }
              }, (item: FileItem): string => item.path + '|' + item.modified + '|' + item.size)
            }.width('100%').height('100%').columnsTemplate('1fr 1fr').columnsGap(10).rowsGap(10)
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
              .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
              .padding({ bottom: this.library === 'folder' && !this.selection.length ? 59 : 0 })
          } else {
            List() {
              ForEach(this.visible(), (item: FileItem) => {
                ListItem() { this.fileRow(item) }
              }, (item: FileItem): string => item.path + '|' + item.modified + '|' + item.size)
            }.width('100%').height('100%')
              .divider({ strokeWidth: 1, color: LINE, startMargin: 58, endMargin: 10 })
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
              .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
              .contentEndOffset(this.library === 'folder' && !this.selection.length ? 69 : 0)
          }
        }.width('100%').height('100%').onRefreshing(() => { this.refreshView(); })
        if (!this.selection.length && this.library === 'folder') {
          Button('＋').fontSize(26).fontColor(WHITE).backgroundColor(BLUE).width(53).height(53).padding(0)
            .type(ButtonType.Circle).accessibilityText('新增文件或文件夹')
            .margin({ right: 12, bottom: 12 }).onClick(() => { this.showAdd(); })
        }
      }.layoutWeight(1).width('100%').padding({ left: 18, right: 18, bottom: 8 })
    }.width('100%').layoutWeight(1)
  }

  @Builder
  transferStatus() {
    Column({ space: 7 }) {
      Row({ space: 10 }) {
        Text(this.transferLabel).fontSize(13).fontColor(INK).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button('取消').fontSize(12).height(30).fontColor(BLUE).backgroundColor(WHITE)
          .onClick(() => { this.transfer?.cancel(); })
      }.width('100%')
      Progress({ value: this.fraction * 100, total: 100, type: ProgressType.Linear }).color(BLUE)
        .backgroundColor(LINE).width('100%')
    }.width('100%').padding(10).backgroundColor(PALE_BLUE).borderRadius(12)
  }

  @Builder
  transfersScreen() {
    Column({ space: 14 }) {
      if (!this.history.length && !this.transferLabel) {
        Text('暂无传输记录').fontSize(15).fontColor(MUTED).width('100%').margin({ top: 12 })
      }
      List({ space: 8 }) {
        ForEach(this.history, (item: HistoryRow) => {
          ListItem() {
            Column({ space: 5 }) {
              Text(item.label).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK).width('100%')
              Text(item.detail).fontSize(13).fontColor(item.finished ? MUTED : '#8E3725').width('100%')
              if (item.date) {
                Text(item.date).fontSize(12).fontColor(MUTED).width('100%')
              }
              if (item.retry?.length) {
                this.action('重试下载', () => { this.download(item.retry ?? []); })
              }
            }.padding(13).width('100%').borderRadius(13).backgroundColor(WHITE)
          }
        }, (item: HistoryRow): string => String(item.id))
      }.layoutWeight(1).width('100%')
    }.width('100%').layoutWeight(1).padding({ left: 20, right: 20, top: 10 })
  }

  @Builder
  bottomTab(text: string, mark: string, selected: boolean, run: () => void) {
    Column({ space: 2 }) {
      Text(mark).fontSize(22).fontColor(selected ? BLUE : MUTED)
      Text(text).fontSize(12).fontColor(selected ? BLUE : MUTED)
        .fontWeight(selected ? FontWeight.Bold : FontWeight.Medium)
    }.height(50).layoutWeight(1).justifyContent(FlexAlign.Center)
      .borderRadius(12).backgroundColor(selected ? PALE_BLUE : WHITE)
      .accessibilityText(text).onClick(run)
  }

  @Builder
  footer() {
    Column({ space: 8 }) {
      if (this.transferLabel) {
        this.transferStatus()
      }
      if (this.status) {
        Row() {
          Text(this.status).fontSize(13).fontColor(INK).layoutWeight(1)
          Button('×').fontSize(18).fontColor(BLUE).backgroundColor(Color.Transparent).height(34)
            .accessibilityText('关闭提示').onClick(() => { this.status = ''; })
        }.width('100%').padding({ left: 12, right: 3 }).backgroundColor(PALE_BLUE).borderRadius(12)
      }
      Row({ space: 4 }) {
        this.bottomTab('文件', '▤', this.tab === 'files' && this.library === 'folder', () => {
          this.tab = 'files';
          this.useLibrary('folder');
        })
        this.bottomTab('收藏', '☆', this.tab === 'files' && this.library === 'favorites', () => {
          this.tab = 'files';
          this.useLibrary('favorites');
        })
        this.bottomTab('最近', '◷', this.tab === 'files' && this.library === 'recent', () => {
          this.tab = 'files';
          this.useLibrary('recent');
        })
        this.bottomTab('传输', '⇅', this.tab === 'transfers', () => { this.tab = 'transfers'; })
      }.width('100%')
    }.padding({ left: 14, right: 14, top: 6, bottom: 9 }).width('100%')
      .border({ width: { top: 1 }, color: LINE })
  }

  @Builder
  details(item: FileItem) {
    Text((item.directory ? '文件夹' : sizeLabel(item.size)) + (item.modified ? '  ·  ' + item.modified.slice(0, 10) : ''))
      .fontSize(13).fontColor(MUTED).width('100%')
    Row({ space: 8 }) {
      this.action('下载', () => { this.download([item]); }, true)
      if (!item.directory && item.size <= 1024 * 1024 && isText(item)) {
        this.action('预览', () => { this.showPreview(item); })
      } else if (/\.(png|jpe?g|gif|webp|bmp)$/i.test(item.name) && item.size <= 20 * 1024 * 1024) {
        this.action('预览', () => { this.showPreview(item); })
      }
      this.action('重命名', () => { this.showForm('rename', '重命名', item.name); })
    }.width('100%')
    Row({ space: 8 }) {
      this.action(this.favorites.some((entry: FileItem) => entry.path === item.path) ? '取消收藏' : '收藏',
        () => { this.favorite(item); })
      if (this.library !== 'folder') {
        this.action('所在目录', () => { this.closeSheet(); this.load(parentPath(item.path)); })
      }
      if (!item.directory && isArchive(item.name)) {
        this.action('解压', () => {
          this.showForm('extract', '解压到同级目录', item.name.replace(/\.(zip|tar\.gz|tgz)$/i, '') + '-解压');
        })
      } else {
        this.action('压缩', () => { this.showArchive([item]); })
      }
    }.width('100%')
    Row({ space: 8 }) {
      this.action('复制', () => { this.stage([item], 'copy'); })
      this.action('移动', () => { this.stage([item], 'move'); })
      this.action('删除', () => { this.askDelete([item]); })
    }.width('100%')
  }

  @Builder
  modalSurface() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column().width('100%').height('100%').backgroundColor('#66132943').onClick(() => { this.closeSheet(); })
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Text(this.title).fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          this.action('关闭', () => { this.closeSheet(); })
        }.width('100%')
        if (this.sheet === 'details' && this.active) {
          this.details(this.active)
        } else if (this.sheet === 'sort') {
          Row({ space: 8 }) {
            ForEach(['名称', '最新', '大小'], (option: string) => {
              this.action(option, () => {
                this.sort = option; this.saveLibrary(); this.closeSheet();
              }, this.sort === option)
            })
          }.width('100%')
          this.action(this.reversed ? '切回默认顺序' : '反转排列顺序', () => {
            this.reversed = !this.reversed; this.saveLibrary(); this.closeSheet();
          })
        } else if (this.sheet === 'type') {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            ForEach(FILE_TYPES, (kind: string) => {
              this.action(kind, () => {
                this.kind = kind; this.selection = []; this.closeSheet();
              }, this.kind === kind)
            })
          }.width('100%')
        } else if (this.sheet === 'add') {
          Row({ space: 8 }) {
            this.action('上传文件', () => { this.selectUploads(); }, true)
            this.action('新建文件夹', () => { this.showForm('new', '新建文件夹'); })
          }.width('100%')
        } else if (this.sheet === 'batch') {
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
            this.action('全选当前结果', () => {
              this.selection = this.visible().map((item: FileItem): string => item.path);
              this.closeSheet();
            })
            this.action('复制', () => { this.stage(this.chosen(), 'copy'); })
            this.action('移动', () => { this.stage(this.chosen(), 'move'); })
            this.action('删除', () => { this.askDelete(this.chosen()); })
            this.action('压缩', () => { this.showArchive(this.chosen()); })
          }.width('100%')
        } else if (this.sheet === 'new' || this.sheet === 'rename' || this.sheet === 'archive' ||
          this.sheet === 'extract') {
          TextInput({ placeholder: '名称', text: this.field }).height(49).backgroundColor(WHITE)
            .fontColor(INK).onChange((value: string) => { this.field = value; })
          if (this.status) {
            Text(this.status).fontSize(13).fontColor('#8E3725').width('100%')
          }
          Button(this.editorBusy ? '正在处理…' : '确定').height(44).backgroundColor(BLUE).fontColor(WHITE)
            .enabled(!this.editorBusy).onClick(() => {
              if (this.sheet === 'archive' || this.sheet === 'extract') {
                this.applyArchive();
              } else {
                this.applyName();
              }
            })
        } else if (this.sheet === 'delete') {
          Text('该操作会删除服务器上的文件。').fontSize(14).fontColor(MUTED).width('100%')
          Button('确认删除').backgroundColor('#8E3725').fontColor(WHITE).height(44)
            .onClick(() => { this.remove(); })
        } else if (this.sheet === 'overwrite') {
          Text('上传的新文件将替换服务器上的同名文件。').fontSize(14).fontColor(MUTED).width('100%')
          this.action('确认覆盖', () => { this.overwrite(); }, true)
        } else if (this.sheet === 'account') {
          Text(this.username || this.serverSource).fontSize(16).fontColor(INK).width('100%')
          Text(this.serverOrigin).fontSize(13).fontColor(MUTED).width('100%')
          Row({ space: 7 }) {
            this.action('服务器设置', () => { this.showServer(); })
            this.action('版本更新', () => { this.showUpdates(); })
            this.action('退出登录', () => { this.signOut(); }, true)
          }.width('100%')
        } else if (this.sheet === 'server') {
          TextInput({ placeholder: '服务器地址', text: this.addressInput }).height(49).backgroundColor(WHITE)
            .fontColor(INK).onChange((value: string) => { this.addressInput = value; })
          TextInput({ placeholder: '目录来源名称', text: this.sourceInput }).height(49).backgroundColor(WHITE)
            .fontColor(INK).onChange((value: string) => { this.sourceInput = value; })
          if (this.settingsError) {
            Text(this.settingsError).fontSize(13).fontColor('#8E3725').width('100%')
          }
          this.action('保存', () => { this.saveServer(); }, true)
        } else if (this.sheet === 'updates') {
          Text('当前版本 ' + this.installedVersion).fontSize(14).fontColor(MUTED).width('100%')
          if (this.pendingUpdate) {
            Text('v' + this.pendingUpdate.version + ' 已下载，等待签名和安装。')
              .fontSize(15).fontColor(INK).width('100%')
            Row({ space: 8 }) {
              this.action('打开', () => { this.openUpdate(); }, true)
              this.action('保存到文件', () => { this.exportUpdate(); })
            }.width('100%')
          } else if (this.updateBusy) {
            Row({ space: 9 }) {
              LoadingProgress().width(25).height(25).color(BLUE)
              Text(this.updateNote || '正在检查 GitHub…').fontSize(14).fontColor(MUTED)
            }.width('100%')
          } else if (this.offeredUpdate) {
            Text('v' + this.offeredUpdate.version + '  ·  ' + sizeLabel(this.offeredUpdate.bytes))
              .fontSize(15).fontColor(INK).width('100%')
            this.action('下载更新', () => { this.downloadUpdate(); }, true)
          } else {
            this.action('检查更新', () => { this.checkUpdate(); }, true)
          }
          if (this.updateNote && !this.updateBusy) {
            Text(this.updateNote).fontSize(13).fontColor(MUTED).width('100%')
          }
        } else if (this.sheet === 'preview') {
          if (this.previewUri) {
            Image(this.previewUri).objectFit(ImageFit.Contain).width('100%').height(330)
          } else {
            Scroll() {
              Text(this.preview).fontSize(13).fontFamily('monospace').fontColor(INK)
                .width('100%').copyOption(CopyOptions.LocalDevice)
            }.width('100%').constraintSize({ maxHeight: 330 }).align(Alignment.TopStart)
          }
          if (this.previewTextReady && this.active) {
            this.action('编辑文本', () => { if (this.active) { this.beginEdit(this.active); } }, true)
          }
        } else if (this.sheet === 'editor') {
          TextArea({ text: this.editorText, placeholder: '输入文本' }).width('100%').height(230)
            .fontFamily('monospace').fontSize(14).backgroundColor(WHITE).fontColor(INK)
            .onChange((value: string) => { this.editorText = value; })
          if (this.editorNote) {
            Text(this.editorNote).fontSize(13).fontColor('#8E3725').width('100%')
          }
          Button(this.editorBusy ? '保存中…' : '保存到服务器').backgroundColor(BLUE).fontColor(WHITE)
            .enabled(!this.editorBusy && this.editorText !== this.editorOriginal)
            .onClick(() => { this.saveEdit(); })
        } else if (this.sheet === 'discard-edit') {
          Text('还有未保存的修改。').fontSize(14).fontColor(MUTED).width('100%')
          Row({ space: 8 }) {
            this.action('继续编辑', () => { this.sheet = 'editor'; }, true)
            this.action('放弃修改', () => { this.editorText = this.editorOriginal; this.sheet = 'preview'; })
          }.width('100%')
        }
      }.width('100%').constraintSize({ maxWidth: 520 }).padding({ left: 18, right: 18, top: 17, bottom: 24 })
        .backgroundColor(PAPER).borderRadius({ topLeft: 24, topRight: 24 })
    }.width('100%').height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.ready) {
        Column() {
          this.heading()
          if (this.tab === 'files') {
            this.fileScreen()
          } else {
            this.transfersScreen()
          }
          this.footer()
        }.width('100%').constraintSize({ maxWidth: 680 }).height('100%')
      } else {
        this.loginScreen()
      }
      if (this.sheet) {
        this.modalSurface()
      }
    }.width('100%').height('100%').backgroundColor(WHITE)
  }
}
