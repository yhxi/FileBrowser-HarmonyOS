import { common, Want, wantConstant } from '@kit.AbilityKit';
import { preferences, uniformTypeDescriptor } from '@kit.ArkData';
import { LengthMetrics } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { fileIo as fs, fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { pdfService, pdfViewManager, PdfView } from '@kit.PDFKit';
import { systemShare } from '@kit.ShareKit';
import { ApiError, DEFAULT_SOURCE, FileItem, FileService, ShareLink, TransferControl, childPath, describeFileError, parentPath,
  temporaryFileError } from '../services/FileService';
import { UpdatePackage, UpdateService, releaseNotes } from '../services/UpdateService';
import { Breadcrumb, FILE_TYPES, availableName, breadcrumbs, displayFiles, fileType, isArchive, nameParts } from '../services/Library';
import { SavedLogin, clearLogin, readLogin, writeLogin } from '../services/LoginVault';
import { DirectorySummary, RenameTarget, TypeCount, buildRenames, fileCsv, filterAdvanced, summarize, validName } from '../services/FileTools';
import { OfflineEntry, OfflineStore } from '../services/OfflineStore';
import { RelocationStep, invalidDestination, planRelocation, relocationConflicts, relocationItems, sameRelocationTargets } from '../services/Relocation';
import { TransferRate, historyFailed, publishTransferProgress, startTransferBackground, stopTransferBackground } from '../services/TransferSupport';

const INK = '#142842';
const MUTED = '#60758B';
const BLUE = '#1075E6';
const PALE_BLUE = '#EAF4FF';
const PAPER = '#F3F6FB';
const LINE = '#E5ECF4';
const WHITE = '#FFFFFF';
const FILE_SELECT_WIDTH = 34;
const FILE_ICON_WIDTH = 32;
const FILE_SIZE_WIDTH = 54;
const FILE_MENU_WIDTH = 32;
const FILE_COLUMN_GAP = 5;

@Component
struct BottomDestination {
  icon: Resource = $r('app.media.ui_folder');
  label: string = '';
  @Prop active: boolean = false;
  onActivate: () => void = () => {};

  build() {
    Button() {
      Column({ space: 3 }) {
        Image(this.icon).width(20).height(20).opacity(this.active ? 1 : 0.63)
        Text(this.label).fontSize(11).fontColor(this.active ? BLUE : MUTED)
          .fontWeight(this.active ? FontWeight.Bold : FontWeight.Medium)
      }.width('100%')
    }.type(ButtonType.Normal).layoutWeight(1).height(51).padding(0).borderRadius(10)
      .stateEffect(false).backgroundColor(this.active ? PALE_BLUE : WHITE)
      .accessibilityText(this.active ? this.label + '，当前页面' : this.label)
      .onClick(() => { this.onActivate(); })
  }
}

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
  upload?: UploadJob;
  offline?: FileItem;
  bytes?: number;
  download?: DownloadResult;
}

interface DownloadResult {
  name: string;
  path: string;
  uri: string;
  cachedUntil: number;
}

interface UploadJob {
  uri: string;
  name: string;
  folder: string;
}

interface UploadEntry {
  id: number;
  job: UploadJob;
  state: string;
}

interface BrowseSnapshot {
  library: string;
  path: string;
  filter: string;
  kind: string;
  sort: string;
  reversed: boolean;
  grid: boolean;
  searched: string;
  results: FileItem[];
  files: FileItem[];
  offset: number;
  modifiedDays: number;
  minimumBytes: number;
  cached: boolean;
}

interface CachedDirectory {
  path: string;
  files: FileItem[];
}

interface PdfPosition {
  path: string;
  modified: string;
  page: number;
}

interface LocalLibrary {
  favorites: FileItem[];
  recent: FileItem[];
  history: HistoryRow[];
  grid: boolean;
  sort: string;
  reversed: boolean;
  cached?: CachedDirectory;
  pdfPositions?: PdfPosition[];
  recentDestinations?: string[];
  pinnedFolders?: FileItem[];
  recentSearches?: string[];
}

interface FolderPosition {
  path: string;
  offset: number;
}

interface RelocationFailure {
  item: FileItem;
  reason: string;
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
  private backgroundOwner?: TransferControl;
  private backgroundNotification?: backgroundTaskManager.ContinuousTaskNotification;
  private backgroundActive: boolean = false;
  private backgroundQueue: Promise<void> = Promise.resolve();
  private lastTransferNotification: number = 0;
  private transferRate: TransferRate = new TransferRate();
  private taskCancelled = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (this.backgroundNotification?.continuousTaskId === info.id) {
      this.backgroundNotification = undefined;
      this.backgroundActive = false;
      this.onTransferForeground();
    }
  };
  private taskSuspended = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (this.backgroundNotification?.continuousTaskId === info.continuousTaskId) {
      this.backgroundActive = !info.suspendState;
      this.onTransferForeground();
    }
  };
  private loadVersion: number = 0;
  private sequence: number = 0;
  private relocating: FileItem[] = [];
  private relocationAction: string = 'copy';
  private relocationListing: FileItem[] = [];
  private relocationRequest: number = 0;
  private active?: FileItem;
  private conflictResolve?: (choice: string) => void;
  private conflictChoiceAll: string = '';
  private browseStack: BrowseSnapshot[] = [];
  private cachedDirectory?: CachedDirectory;
  private listScroller: Scroller = new Scroller();
  private gridScroller: Scroller = new Scroller();
  private pdfController: pdfViewManager.PdfController = new pdfViewManager.PdfController();
  private previewSequence: number = 0;
  private previewHandedOff: boolean = false;
  private offlineStore?: OfflineStore;
  private offlineTarget?: OfflineEntry;
  private renameItems: FileItem[] = [];
  private toolTicket: number = 0;
  private textDestination: string = '/';
  private previewPath: string = '';
  private previewBrowse?: BrowseSnapshot;
  private folderPosition?: FolderPosition;
  private pdfPositions: PdfPosition[] = [];
  private settings?: preferences.Preferences;
  private updater?: UpdateService;
  private lastDownloadFolder: string = '';
  private libraryKey: string = '';
  private archiveItems: FileItem[] = [];
  private editorOriginal: string = '';

  @StorageLink('fileSpaceForeground') @Watch('onTransferForeground') fileSpaceForeground: boolean = true;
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
  @State recentDestinations: string[] = [];
  @State relocationFolder: string = '/';
  @State relocationFolders: FileItem[] = [];
  @State relocationLoading: boolean = false;
  @State relocationError: string = '';
  @State relocationClashes: FileItem[] = [];
  @State relocationFailures: RelocationFailure[] = [];
  @State relocationSummary: string = '';
  @State relocationPlan: RelocationStep[] = [];
  @State pinnedFolders: FileItem[] = [];
  @State recentSearches: string[] = [];
  @State shareLinks: ShareLink[] = [];
  @State createdShare?: ShareLink = undefined;
  @State revokeTarget?: ShareLink = undefined;
  @State shareNote: string = '';
  @State shareDays: number = 7;
  @State searchScope: string = '';
  @State searchScopeInput: string = '';
  @State transferLabel: string = '';
  @State transferPaused: boolean = false;
  @State transferBytes: number = 0;
  @State transferTotal: number = 0;
  @State transferSpeed: number = 0;
  @State transferGroup: string = 'running';
  @State fraction: number = 0;
  @State history: HistoryRow[] = [];
  @State serverOrigin: string = '';
  @State serverSource: string = DEFAULT_SOURCE;
  @State addressInput: string = '';
  @State settingsError: string = '';
  @State installedVersion: string = '';
  @State directDownloadFolder: string = '';
  @State downloadDirectoryBusy: boolean = false;
  @State downloadDirectoryNote: string = '';
  @State pendingUpdate?: UpdatePackage = undefined;
  @State updateBusy: boolean = false;
  @State updateNote: string = '';
  @State updatePercent: number = -1;
  @State latestVersion: string = '';
  @State latestNotes: string = '';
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
  @State settingsPage: string = '';
  @State testing: boolean = false;
  @State testPassed: boolean = false;
  @State showOtp: boolean = false;
  @State selecting: boolean = false;
  @State previewPdf: boolean = false;
  @State previewTextLines: string[] = [];
  @State previewLine: number = 0;
  @State previewQuery: string = '';
  @State previewJump: string = '';
  @State previewNotice: string = '';
  @State uploadQueue: UploadEntry[] = [];
  @State conflictAll: boolean = false;
  @State conflictName: string = '';
  @State folderError: string = '';
  @State cachedListing: boolean = false;
  @State pendingDelete: FileItem[] = [];
  @State failedPath: string = '';
  @State offlineFiles: OfflineEntry[] = [];
  @State modifiedDays: number = 0;
  @State minimumBytes: number = 0;
  @State toolBusy: boolean = false;
  @State toolNote: string = '';
  @State hashA: string = '';
  @State hashB: string = '';
  @State compareItems: FileItem[] = [];
  @State renamePrefix: string = '';
  @State numberRenames: boolean = false;
  @State renamePreview: RenameTarget[] = [];
  @State directorySummary?: DirectorySummary = undefined;
  @State pastedText: string = '';

  aboutToAppear(): void {
    try {
      backgroundTaskManager.on('continuousTaskCancel', this.taskCancelled);
    } catch {
      // Cancellation events require API 15.
    }
    try {
      backgroundTaskManager.on('continuousTaskSuspend', this.taskSuspended);
    } catch {
      // Suspension events require API 20.
    }
    this.initialize();
    this.cleanOldDocuments();
  }

  aboutToDisappear(): void {
    this.saveFolderPosition();
    try {
      backgroundTaskManager.off('continuousTaskCancel', this.taskCancelled);
    } catch {
      // API 12–14 have no cancellation listener to remove.
    }
    try {
      backgroundTaskManager.off('continuousTaskSuspend', this.taskSuspended);
    } catch {
      // API 12–19 have no suspension listener to remove.
    }
  }

  private async initialize(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const store = await preferences.getPreferences(context, { name: 'file-space' });
      this.settings = store;
      this.lastDownloadFolder = store.getSync('download-folder-uri', '') as string;
      this.directDownloadFolder = store.getSync('direct-download-folder', '') as string;
      const saved = store.getSync('server-settings', '') as string;
      if (saved) {
        const server = JSON.parse(saved) as ServerSettings;
        this.serverOrigin = server.origin;
        this.addressInput = server.origin;
        this.serverSource = server.source;
        this.service.configure(server.origin, server.source);
        this.resumeLogin();
      }
      this.updater = new UpdateService(context, store);
      this.installedVersion = this.updater.installedVersion;
      this.pendingUpdate = await this.updater.restore();
      if (this.pendingUpdate) {
        this.latestVersion = this.pendingUpdate.version;
        this.latestNotes = releaseNotes(this.pendingUpdate.notes);
      } else {
        this.checkUpdate(true);
      }
    } catch {
      this.status = '无法读取应用设置，请重新打开应用。';
    }
  }

  private showServer(): void {
    this.addressInput = this.serverOrigin;
    this.settingsError = '';
    this.settingsPage = 'server';
  }

  private enteredOrigin(): string {
    const origin = this.addressInput.trim().replace(/\/+$/, '');
    return /^https?:\/\/(?:\[[0-9a-f:]+\]|[a-z0-9.-]+)(?::[0-9]{1,5})?$/i.test(origin) ? origin : '';
  }

  private async testConnection(): Promise<void> {
    const origin = this.enteredOrigin();
    this.testPassed = false;
    if (!origin) {
      this.status = '请输入完整的服务器地址，例如 https://file.example.com。';
      return;
    }
    if (!this.username.trim() || !this.password || this.testing || this.busy) {
      return;
    }
    this.testing = true;
    this.status = '';
    try {
      const client = new FileService();
      client.configure(origin, origin === this.serverOrigin ? this.serverSource : DEFAULT_SOURCE);
      await client.login(this.username.trim(), this.password, this.otp.trim());
      await client.list('/');
      this.testPassed = true;
      this.status = '测试通过，可以登录。';
    } catch (error) {
      if (error instanceof ApiError && (error.status === 401 || error.status === 403)) {
        this.showOtp = true;
      }
      this.status = this.explain(error as Error);
    } finally {
      this.testing = false;
    }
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
          await this.restoreFolder();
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
      if (this.cachedDirectory && this.isNetworkError(error as Error)) {
        this.path = this.cachedDirectory.path;
        this.files = this.cachedDirectory.files;
        this.ready = true;
        this.failedPath = this.path;
        this.folderError = this.explain(error as Error);
        this.cachedListing = true;
        this.applyFolderPosition(this.folderPosition);
      } else {
        this.status = this.explain(error as Error);
      }
    } finally {
      this.busy = false;
    }
  }

  private async saveServer(): Promise<void> {
    const origin = this.enteredOrigin();
    const source = origin === this.serverOrigin ? this.serverSource : DEFAULT_SOURCE;
    if (!origin) {
      this.settingsError = '请输入完整的服务器地址，例如 http://服务器地址:3923。';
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
    this.useLibrary('folder');
    this.password = '';
    this.otp = '';
    this.tab = 'files';
    this.settingsPage = '';
    this.closeSheet();
    await this.resumeLogin();
  }

  private showUpdates(): void {
    this.title = '版本更新';
    this.sheet = 'updates';
  }

  private async checkUpdate(silent: boolean = false): Promise<void> {
    const updater = this.updater;
    if (!updater || this.updateBusy || this.pendingUpdate) {
      return;
    }
    this.updateBusy = true;
    this.updateNote = '';
    this.updatePercent = -1;
    try {
      const release = await updater.check();
      this.latestVersion = release?.version ?? '';
      this.latestNotes = release?.notes ?? '';
      const update = release?.update;
      if (!update) {
        if (!silent || this.sheet === 'updates') {
          this.updateNote = '已是最新版本。';
        }
        return;
      }
      this.updatePercent = 0;
      this.updateNote = '正在下载 v' + update.version;
      await updater.download(update, (received: number): void => {
        const percent = Math.min(99, Math.floor(100 * received / update.bytes));
        this.updatePercent = Math.max(this.updatePercent, percent);
      }, (): void => {
        this.updatePercent = 100;
        this.updateNote = '正在校验更新包…';
      });
      this.pendingUpdate = update;
      this.updateNote = '';
    } catch (error) {
      const wasPreparing = this.updateNote.length > 0;
      this.updateNote = !silent || this.sheet === 'updates' || wasPreparing
        ? ((error as Error).message || '无法完成更新，请重新检查。') : '';
    } finally {
      this.updateBusy = false;
      this.updatePercent = -1;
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
      if ((this.sheet === 'relocation-conflicts' || this.sheet === 'relocation-preview') && !this.toolBusy) {
        this.backToDestination();
      } else if (this.sheet === 'file-more') {
        this.sheet = 'details';
      } else {
        this.closeSheet();
      }
      return true;
    }
    if (this.settingsPage) {
      this.backFromSettings();
      return true;
    }
    if (this.tab !== 'files') {
      this.tab = 'files';
      return true;
    }
    if (this.selecting) {
      this.endSelection();
      return true;
    }
    if (this.ready && this.browseStack.length) {
      this.restoreBrowse();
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
    return describeFileError(error, this.ready);
  }

  private isNetworkError(error: Error): boolean {
    return temporaryFileError(error);
  }

  private captureBrowse(): BrowseSnapshot {
    let offset = 0;
    try {
      offset = (this.grid ? this.gridScroller : this.listScroller).currentOffset().yOffset;
    } catch {
      // There may be no mounted scroller before the first folder loads.
    }
    return { library: this.library, path: this.path, filter: this.filter, kind: this.kind,
      sort: this.sort, reversed: this.reversed, grid: this.grid, searched: this.searched,
      results: this.results, files: this.files, offset: Math.max(0, offset),
      modifiedDays: this.modifiedDays, minimumBytes: this.minimumBytes, cached: this.cachedListing };
  }

  private saveFolderPosition(reset: boolean = false): void {
    if (!this.settings || !this.libraryKey || !this.ready || this.library !== 'folder' ||
      this.tab !== 'files' || this.folderError) {
      return;
    }
    const position: FolderPosition = { path: this.path, offset: reset ? 0 : this.captureBrowse().offset };
    this.folderPosition = position;
    try {
      this.settings.putSync(this.libraryKey + ':position', JSON.stringify(position));
      this.settings.flush().catch(() => {});
    } catch {
      // A later scroll or background event can save the position again.
    }
  }

  private applyFolderPosition(position?: FolderPosition): void {
    if (!position || position.path !== this.path || !this.ready) {
      return;
    }
    const version = this.loadVersion;
    setTimeout(() => {
      if (version === this.loadVersion && this.tab === 'files' && this.library === 'folder') {
        (this.grid ? this.gridScroller : this.listScroller).scrollTo({ xOffset: 0, yOffset: position.offset });
      }
    }, 100);
  }

  private async restoreFolder(): Promise<void> {
    const position = this.folderPosition;
    let path = position?.path ?? this.cachedDirectory?.path ?? '/';
    for (;;) {
      await this.load(path, false, true);
      if (!this.folderMissing || path === '/') {
        break;
      }
      path = parentPath(path);
    }
    if (this.ready && !this.folderError && this.path === path) {
      if (position?.path === path) {
        this.folderPosition = position;
        this.applyFolderPosition(position);
      } else {
        this.saveFolderPosition(true);
      }
    }
  }

  private togglePinnedFolder(item: FileItem): void {
    if (!item.directory) {
      return;
    }
    const existing = this.pinnedFolders.some((folder: FileItem): boolean => folder.path === item.path);
    this.pinnedFolders = existing ? this.pinnedFolders.filter((folder: FileItem): boolean => folder.path !== item.path) :
      [item, ...this.pinnedFolders].slice(0, 30);
    this.saveLibrary();
    this.closeSheet();
    this.status = existing ? '已移除快捷目录' : '已添加快捷目录';
  }

  private async browse(path: string): Promise<void> {
    if ((this.library === 'folder' && path === this.path) || this.busy) {
      return;
    }
    const previous = this.captureBrowse();
    await this.load(path);
    if (this.ready && this.library === 'folder' && this.path === path && !this.folderError) {
      this.browseStack = [...this.browseStack.slice(-19), previous];
    }
  }

  private restoreBrowse(): void {
    const previous = this.browseStack.pop();
    if (!previous) {
      return;
    }
    const version = ++this.loadVersion;
    this.busy = false;
    this.status = '';
    this.folderError = '';
    this.cachedListing = previous.cached;
    this.failedPath = '';
    this.library = previous.library;
    this.path = previous.path;
    this.filter = previous.filter;
    this.kind = previous.kind;
    this.modifiedDays = previous.modifiedDays;
    this.minimumBytes = previous.minimumBytes;
    this.sort = previous.sort;
    this.reversed = previous.reversed;
    this.grid = previous.grid;
    this.results = previous.results;
    this.searched = previous.searched;
    this.files = previous.files;
    this.endSelection();
    setTimeout(() => {
      if (version === this.loadVersion) {
        (this.grid ? this.gridScroller : this.listScroller).scrollTo({ xOffset: 0, yOffset: previous.offset });
        this.saveFolderPosition();
      }
    }, 80);
  }

  private restoreLibrary(user: string): void {
    this.libraryKey = 'library:' + JSON.stringify([this.serverOrigin, this.serverSource, user]);
    this.favorites = [];
    this.recent = [];
    this.history = [];
    this.grid = false;
    this.sort = '名称';
    this.reversed = false;
    this.cachedDirectory = undefined;
    this.cachedListing = false;
    this.pdfPositions = [];
    this.recentDestinations = [];
    this.pinnedFolders = [];
    this.recentSearches = [];
    this.searchScope = '';
    this.folderPosition = undefined;
    this.browseStack = [];
    this.offlineFiles = [];
    this.offlineStore = undefined;
    try {
      if (this.settings) {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        this.offlineStore = new OfflineStore(context.filesDir, this.settings, this.libraryKey);
        this.offlineFiles = this.offlineStore.read();
      }
      const saved = this.settings?.getSync(this.libraryKey, '') as string;
      const savedPosition = this.settings?.getSync(this.libraryKey + ':position', '') as string;
      if (savedPosition) {
        this.folderPosition = JSON.parse(savedPosition) as FolderPosition;
      }
      if (saved) {
        const data = JSON.parse(saved) as LocalLibrary;
        this.favorites = data.favorites ?? [];
        this.recent = data.recent ?? [];
        this.history = data.history ?? [];
        this.grid = data.grid ?? false;
        this.sort = data.sort ?? '名称';
        this.reversed = data.reversed ?? false;
        this.cachedDirectory = data.cached;
        this.pdfPositions = data.pdfPositions ?? [];
        this.recentDestinations = data.recentDestinations ?? [];
        this.pinnedFolders = data.pinnedFolders ?? [];
        this.recentSearches = data.recentSearches ?? [];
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
      grid: this.grid, sort: this.sort, reversed: this.reversed, cached: this.cachedDirectory,
      pdfPositions: this.pdfPositions, recentDestinations: this.recentDestinations,
      pinnedFolders: this.pinnedFolders, recentSearches: this.recentSearches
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
    this.endSelection();
    this.kind = '全部';
    this.modifiedDays = 0;
    this.minimumBytes = 0;
    this.folderError = '';
    this.failedPath = '';
    this.browseStack = [];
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
    this.tab = 'files';
    if (this.library !== 'search') {
      const previous = this.captureBrowse();
      const trail = [...this.browseStack.slice(-19), previous];
      this.useLibrary('search');
      this.browseStack = trail;
      this.searchScope = '';
    } else {
      this.endSelection();
    }
    this.filter = term;
    this.searched = term;
    this.recentSearches = [term, ...this.recentSearches.filter((word: string): boolean => word !== term)].slice(0, 8);
    this.saveLibrary();
    this.results = [];
    this.busy = true;
    this.status = '';
    const version = ++this.loadVersion;
    try {
      const matches = await this.service.search(term, this.searchScope);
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

  private searchCurrentFolder(): void {
    if (this.library !== 'search') {
      return;
    }
    const term = this.filter;
    const previous = this.browseStack[this.browseStack.length - 1];
    if (this.browseStack.length) {
      this.restoreBrowse();
    }
    if (previous?.library !== 'folder') {
      this.useLibrary('folder');
    }
    this.filter = term;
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
    this.pinnedFolders = this.pinnedFolders.filter((other: FileItem): boolean =>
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
    this.pinnedFolders = this.pinnedFolders.map(remap);
    this.saveLibrary();
  }

  private folderMissing: boolean = false;

  private async load(path: string, probing: boolean = false, restoring: boolean = false): Promise<void> {
    const version = ++this.loadVersion;
    this.busy = true;
    this.status = '';
    this.folderError = '';
    this.failedPath = '';
    this.folderMissing = false;
    try {
      const result = await this.service.list(path);
      if (version !== this.loadVersion) {
        return;
      }
      const differentFolder = this.path !== path || this.library !== 'folder';
      if (differentFolder) {
        this.filter = '';
      }
      this.path = path;
      this.files = result;
      this.library = 'folder';
      this.endSelection();
      this.cachedDirectory = { path: path, files: result.slice(0, 600) };
      this.cachedListing = false;
      this.ready = true;
      this.saveLibrary();
      if (!restoring && differentFolder) {
        this.saveFolderPosition(true);
        this.applyFolderPosition(this.folderPosition);
      }
    } catch (error) {
      if (version !== this.loadVersion) {
        return;
      }
      if (restoring && error instanceof ApiError && error.status === 404) {
        this.folderMissing = true;
      } else if (error instanceof ApiError && error.status === 401) {
        const shouldResume = this.ready && this.rememberLogin && !probing && !restoring;
        this.ready = false;
        this.password = '';
        this.otp = '';
        this.status = probing ? '' : '登录会话已过期，请重新登录后再试。';
        if (shouldResume) {
          this.busy = false;
          await this.resumeLogin();
        }
      } else if (probing && error instanceof ApiError && error.status === 403) {
        this.status = '';
      } else if (this.ready || (this.cachedDirectory && this.isNetworkError(error as Error))) {
        if (!this.ready && this.cachedDirectory) {
          this.path = this.cachedDirectory.path;
          this.files = this.cachedDirectory.files;
          this.ready = true;
        }
        this.failedPath = path;
        if (error instanceof ApiError && (error.status === 403 || error.status === 404)) {
          this.folderError = error.status === 403 ? '没有权限读取这个文件夹。' : '这个文件夹已不存在。';
          if (this.path === path) {
            this.files = [];
            this.cachedDirectory = undefined;
            this.cachedListing = false;
            this.saveLibrary();
          }
        } else if (this.isNetworkError(error as Error)) {
          this.cachedListing = this.cachedDirectory?.path === this.path;
          this.folderError = this.explain(error as Error);
        } else {
          this.folderError = this.explain(error as Error);
        }
      } else {
        this.status = this.explain(error as Error);
      }
    } finally {
      if (version === this.loadVersion) {
        this.busy = false;
      }
    }
  }

  private async signIn(): Promise<void> {
    if (!this.username.trim() || !this.password || this.busy || this.testing) {
      return;
    }
    const origin = this.enteredOrigin();
    if (!origin || !this.settings) {
      this.status = '请输入完整的服务器地址，例如 https://file.example.com。';
      this.testPassed = false;
      return;
    }
    this.busy = true;
    this.status = '';
    try {
      const user = this.username.trim();
      const secret = this.password;
      const otp = this.otp.trim();
      const remember = this.rememberLogin;
      const source = origin === this.serverOrigin ? this.serverSource : DEFAULT_SOURCE;
      this.service.configure(origin, source);
      await this.service.login(user, secret, otp);
      const config: ServerSettings = { origin: origin, source: source };
      this.settings.putSync('server-settings', JSON.stringify(config));
      await this.settings.flush();
      this.serverOrigin = origin;
      this.serverSource = source;
      this.restoreLibrary(user);
      this.password = '';
      this.otp = '';
      await this.restoreFolder();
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
      if (error instanceof ApiError && (error.status === 401 || error.status === 403)) {
        this.showOtp = true;
      }
      this.testPassed = false;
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
    this.history = [];
    this.favorites = [];
    this.recent = [];
    this.results = [];
    this.offlineFiles = [];
    this.offlineStore = undefined;
    this.libraryKey = '';
    this.useLibrary('folder');
    this.path = '/';
    this.filter = '';
    this.status = '';
    this.tab = 'files';
    this.settingsPage = '';
    this.showOtp = false;
    this.testPassed = false;
    this.closeSheet();
  }

  private visible(): FileItem[] {
    const term = this.library === 'search' && this.filter.trim() === this.searched ? '' : this.filter;
    const items = this.library === 'search' && this.searchScope ?
      this.results.filter((item: FileItem): boolean => item.path.startsWith(this.searchScope)) : this.itemsInView();
    return displayFiles(filterAdvanced(items, this.modifiedDays, this.minimumBytes), term, this.kind,
      this.library === 'recent' ? '访问顺序' : this.sort, this.reversed);
  }

  private toggle(item: FileItem): void {
    this.selecting = true;
    this.selection = this.selection.includes(item.path) ?
      this.selection.filter((path: string): boolean => path !== item.path) : [...this.selection, item.path];
  }

  private endSelection(): void {
    this.selecting = false;
    this.selection = [];
  }

  private chosen(): FileItem[] {
    return this.itemsInView().filter((item: FileItem): boolean => this.selection.includes(item.path));
  }

  private openItem(item: FileItem): void {
    if (this.selecting) {
      this.toggle(item);
    } else if (item.directory) {
      this.remember(item);
      this.browse(item.path);
    } else {
      this.remember(item);
      this.showPreview(item);
    }
  }

  private showDetails(item: FileItem): void {
    if (this.selecting) {
      this.toggle(item);
      return;
    }
    this.active = item;
    this.title = item.name;
    this.sheet = 'details';
  }

  private isFileActionSheet(): boolean {
    return this.sheet === 'details' || this.sheet === 'file-more';
  }

  private closeSheet(): void {
    if (this.toolBusy) {
      return;
    }
    if (this.sheet === 'upload-conflict') {
      this.conflictAll = false;
      this.resolveConflict('skip');
      return;
    }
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
    this.relocationRequest++;
    this.toolTicket++;
    this.previewSequence++;
    this.preview = '';
    this.previewTextLines = [];
    if (this.previewPdf) {
      this.rememberPdfPage();
      this.previewPdf = false;
      try {
        this.pdfController.releaseDocument();
      } catch {
        // The viewer may already have released its document.
      }
    }
    if (this.previewPath) {
      if (!this.previewHandedOff) {
        this.removeTempDocument(this.previewPath);
      }
      this.previewPath = '';
      this.previewUri = '';
      this.previewHandedOff = false;
    }
    const browse = this.previewBrowse;
    this.previewBrowse = undefined;
    if (browse) {
      const version = this.loadVersion;
      setTimeout(() => {
        if (!this.previewBrowse && this.tab === 'files' && version === this.loadVersion &&
          this.path === browse.path && this.library === browse.library && this.grid === browse.grid) {
          (this.grid ? this.gridScroller : this.listScroller).scrollTo({ xOffset: 0, yOffset: browse.offset });
        }
      }, 80);
    }
  }

  private rememberPdfPage(): void {
    const item = this.active;
    if (!item) {
      return;
    }
    try {
      const page = this.pdfController.getPageIndex();
      if (page < 0) {
        return;
      }
      const current: PdfPosition = { path: item.path, modified: item.modified, page: page };
      this.pdfPositions = [current,
        ...this.pdfPositions.filter((position: PdfPosition): boolean => position.path !== item.path)].slice(0, 80);
      this.saveLibrary();
    } catch {
      // The viewer may already have been released.
    }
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
      } else if (mode === 'new-file') {
        await this.service.createFile(childPath(folder, name));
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
    if (!items.length || this.toolBusy) {
      return;
    }
    this.pendingDelete = items;
    this.title = '永久删除 ' + items.length + ' 项？';
    this.sheet = 'delete';
  }

  private async remove(): Promise<void> {
    const items = this.pendingDelete;
    if (this.sheet !== 'delete' || !items.length) {
      return;
    }
    this.pendingDelete = [];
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
    const selected = relocationItems(items);
    if (!selected.length || this.toolBusy) {
      return;
    }
    this.relocating = selected;
    this.relocationAction = action;
    this.endSelection();
    this.closeSheet();
    this.status = '';
    this.title = action === 'move' ? '移动到' : '复制到';
    this.sheet = 'relocation';
    this.openRelocationFolder(this.path);
  }

  private async openRelocationFolder(folder: string): Promise<void> {
    const ticket = ++this.relocationRequest;
    this.relocationFolder = folder;
    this.relocationListing = [];
    this.relocationFolders = [];
    this.relocationError = '';
    this.relocationLoading = true;
    try {
      const listing = await this.service.list(folder);
      if (ticket === this.relocationRequest) {
        this.relocationListing = listing;
        this.relocationFolders = displayFiles(listing.filter((item: FileItem): boolean => item.directory),
          '', '全部', '名称', false);
      }
    } catch (error) {
      if (ticket === this.relocationRequest) {
        this.relocationError = this.explain(error as Error);
      }
    } finally {
      if (ticket === this.relocationRequest) {
        this.relocationLoading = false;
      }
    }
  }

  private backToDestination(): void {
    this.title = this.relocationAction === 'move' ? '移动到' : '复制到';
    this.sheet = 'relocation';
  }

  private confirmRelocation(): void {
    if (this.toolBusy || this.relocationLoading || this.relocationError ||
      invalidDestination(this.relocationFolder, this.relocating, this.relocationAction)) {
      return;
    }
    this.relocationClashes = relocationConflicts(this.relocating, this.relocationListing);
    if (this.relocationClashes.length) {
      this.title = this.relocationClashes.length + ' 项同名冲突';
      this.sheet = 'relocation-conflicts';
      return;
    }
    this.previewRelocation('check');
  }

  private previewRelocation(policy: string): void {
    if (this.toolBusy) {
      return;
    }
    this.relocationPlan = planRelocation(this.relocating, this.relocationListing, this.relocationFolder, policy);
    this.relocationError = '';
    this.title = this.relocationAction === 'move' ? '确认移动' : '确认复制';
    this.sheet = 'relocation-preview';
  }

  private async applyRelocation(): Promise<void> {
    if (this.toolBusy) {
      return;
    }
    const folder = this.relocationFolder;
    const action = this.relocationAction;
    const plan = this.relocationPlan;
    this.toolBusy = true;
    this.relocationError = '';
    let completed = 0;
    let skipped = 0;
    const failures: RelocationFailure[] = [];
    try {
      const listing = await this.service.list(folder);
      if (!sameRelocationTargets(plan, this.relocationListing, listing)) {
        this.backToDestination();
        await this.openRelocationFolder(folder);
        this.relocationError = this.relocationError || '目标目录已变化，请重新预览。';
        return;
      }
      for (const step of plan) {
        if (step.action === 'skip') {
          skipped++;
          continue;
        }
        if (step.action === 'blocked') {
          failures.push({ item: step.item, reason: step.reason });
          continue;
        }
        try {
          const replace = step.action === 'replace';
          await this.service.move([step.item], [step.destination], action, replace, !replace);
          if (action === 'move') {
            this.relocateLocal(step.item, step.destination);
          }
          completed++;
        } catch (error) {
          failures.push({ item: step.item, reason: this.explain(error as Error) });
        }
      }
      if (completed) {
        this.recentDestinations = [folder, ...this.recentDestinations.filter((path: string): boolean => path !== folder)]
          .slice(0, 5);
        this.saveLibrary();
        await this.refreshView();
      }
    } catch (error) {
      this.relocationError = this.explain(error as Error);
      return;
    } finally {
      this.toolBusy = false;
    }
    this.relocationFailures = failures;
    this.relocationSummary = '已' + (action === 'move' ? '移动 ' : '复制 ') + completed + ' 项 · 跳过 ' + skipped +
      ' 项 · 失败 ' + failures.length + ' 项';
    this.title = action === 'move' ? '移动结果' : '复制结果';
    this.sheet = 'relocation-result';
  }

  private makePicker(): picker.DocumentViewPicker {
    return new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  private async pickDownloadTarget(name: string, deferCreate: boolean): Promise<string> {
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [name];
    if (deferCreate) {
      options.autoCreateEmptyFile = false;
    }
    options.defaultFilePathUri = this.lastDownloadFolder || undefined;
    let targets: string[];
    try {
      targets = await this.makePicker().save(options);
    } catch (error) {
      if (!options.defaultFilePathUri) {
        throw error as Error;
      }
      options.defaultFilePathUri = undefined;
      targets = await this.makePicker().save(options);
    }
    return targets[0] ?? '';
  }

  private rememberDownloadFolder(uri: string): void {
    if (!uri.startsWith('file://docs/')) {
      return;
    }
    this.lastDownloadFolder = uri.slice(0, uri.lastIndexOf('/'));
    try {
      this.settings?.putSync('download-folder-uri', this.lastDownloadFolder);
      this.settings?.flush().catch(() => {});
    } catch {
      // The current application session still remembers the directory.
    }
  }

  private canAuthorizeDownloadFolder(): boolean {
    return deviceInfo.sdkApiVersion >= 26 &&
      canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection') &&
      canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization');
  }

  private downloadFolderPolicy(uri: string): fileShare.PolicyInfo {
    return { uri: uri, operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
      fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.RENAME_MODE };
  }

  private async configureDownloadFolder(): Promise<void> {
    if (this.downloadDirectoryBusy || !this.canAuthorizeDownloadFolder()) {
      return;
    }
    this.downloadDirectoryBusy = true;
    this.downloadDirectoryNote = '';
    try {
      const options = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      options.maxSelectNumber = 1;
      const folders = await this.makePicker().select(options);
      const folder = folders[0];
      if (!folder) {
        return;
      }
      if (!folder.startsWith('file://docs/')) {
        throw new Error('此目录无法获得保存授权。');
      }
      if (folder !== this.directDownloadFolder) {
        await fileShare.persistPermission([this.downloadFolderPolicy(folder)]);
        await this.setDownloadFolder(folder);
      }
    } catch {
      this.downloadDirectoryNote = '系统未授予目录权限，下载时仍可选择保存位置。';
    } finally {
      this.downloadDirectoryBusy = false;
    }
  }

  private async setDownloadFolder(folder: string): Promise<void> {
    const previous = this.directDownloadFolder;
    this.settings?.putSync('direct-download-folder', folder);
    await this.settings?.flush();
    this.directDownloadFolder = folder;
    if (previous && previous !== folder) {
      await fileShare.revokePermission([this.downloadFolderPolicy(previous)]).catch(() => {});
    }
  }

  private async authorizedDownloadTarget(name: string): Promise<string> {
    const folder = this.directDownloadFolder;
    if (!folder || !this.canAuthorizeDownloadFolder() || !validName(name)) {
      return '';
    }
    try {
      await fileShare.activatePermission([this.downloadFolderPolicy(folder)]);
      this.lastDownloadFolder = folder;
      return folder.replace(/\/+$/, '') + '/' + encodeURIComponent(name);
    } catch {
      return '';
    }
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
    this.resetTransferBytes();
    this.onTransferForeground();
    this.status = '';
    return control;
  }

  private onTransferForeground(): void {
    if (!this.fileSpaceForeground) {
      this.saveFolderPosition();
    }
    if (!this.fileSpaceForeground && this.previewPdf) {
      this.rememberPdfPage();
    }
    const control = this.transfer;
    if (!control) {
      return;
    }
    control.setAvailability(this.fileSpaceForeground, this.backgroundOwner === control && this.backgroundActive);
    if (control.paused !== this.transferPaused) {
      this.transferRate.reset();
      this.transferSpeed = 0;
    }
    this.transferPaused = control.paused;
  }

  private prepareBackground(control: TransferControl): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.backgroundQueue = this.backgroundQueue.then(async (): Promise<void> => {
      if (this.transfer !== control || control.cancelled || !this.fileSpaceForeground) {
        return;
      }
      this.backgroundOwner = control;
      try {
        this.backgroundNotification = await startTransferBackground(context);
        this.backgroundActive = true;
        this.lastTransferNotification = 0;
      } catch {
        this.backgroundActive = false;
      }
      this.onTransferForeground();
    });
    return this.backgroundQueue;
  }

  private releaseBackground(control: TransferControl): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.backgroundQueue = this.backgroundQueue.then(async (): Promise<void> => {
      if (this.backgroundOwner !== control) {
        return;
      }
      const registered = this.backgroundNotification !== undefined;
      this.backgroundOwner = undefined;
      this.backgroundNotification = undefined;
      this.backgroundActive = false;
      this.onTransferForeground();
      if (registered) {
        await stopTransferBackground(context).catch(() => {});
      }
    });
    return this.backgroundQueue;
  }

  private resetTransferBytes(): void {
    this.transferBytes = 0;
    this.transferTotal = 0;
    this.transferSpeed = 0;
    this.transferRate.reset();
  }

  private updateTransferBytes(done: number, total: number): void {
    this.transferBytes = done;
    this.transferTotal = total;
    if (!this.transferPaused) {
      this.transferSpeed = this.transferRate.sample(done);
    }
    const notice = this.backgroundNotification;
    const now = Date.now();
    if (notice && this.backgroundActive && done > 0 && now - this.lastTransferNotification >= 1500) {
      this.lastTransferNotification = now;
      const percent = total > 0 ? Math.min(99, Math.floor(done * 100 / total)) : 0;
      publishTransferProgress(notice.notificationId, this.transferLabel, percent).catch(() => {});
    }
  }

  private appendHistory(label: string, detail: string, finished: boolean, retry?: FileItem[], upload?: UploadJob,
    offline?: FileItem, download?: DownloadResult): void {
    const row: HistoryRow = {
      id: ++this.sequence, label: label, detail: detail, finished: finished, retry: retry, upload: upload,
      offline: offline, download: download, bytes: finished || this.transferBytes > 0 ? this.transferBytes : undefined,
      date: new Date().toLocaleString('zh-CN')
    };
    this.history = [row, ...this.history].slice(0, 160);
    this.saveLibrary();
  }

  private finishTransfer(label: string, detail: string, finished: boolean, retry?: FileItem[], offline?: FileItem,
    download?: DownloadResult): void {
    this.appendHistory(label, detail, finished, retry, undefined, offline, download);
    this.showTransferOutcome(historyFailed(finished, detail));
    this.endTransfer();
  }

  private showTransferOutcome(failed: boolean): void {
    if (this.tab === 'transfers' && this.transferGroup === 'running') {
      this.transferGroup = failed ? 'failed' : 'completed';
    }
  }

  private endTransfer(): void {
    const control = this.transfer;
    this.transfer = undefined;
    if (control && this.backgroundOwner === control) {
      this.releaseBackground(control);
    }
    this.transferLabel = '';
    this.fraction = 0;
    this.transferPaused = false;
    this.resetTransferBytes();
  }

  private cancelTransfer(): void {
    this.transfer?.cancel();
    if (this.conflictResolve) {
      this.resolveConflict('cancel');
    }
  }

  private resolveConflict(choice: string): void {
    const resolve = this.conflictResolve;
    this.conflictResolve = undefined;
    if (this.conflictAll && choice !== 'cancel') {
      this.conflictChoiceAll = choice;
    }
    this.sheet = '';
    resolve?.(choice);
  }

  private waitForConflict(name: string): Promise<string> {
    if (this.conflictChoiceAll) {
      return Promise.resolve(this.conflictChoiceAll);
    }
    this.title = '已有同名文件';
    this.conflictName = name;
    this.conflictAll = false;
    this.sheet = 'upload-conflict';
    return new Promise<string>((resolve: (choice: string) => void) => {
      this.conflictResolve = resolve;
    });
  }

  private updateUpload(id: number, state: string): void {
    this.uploadQueue = this.uploadQueue.map((entry: UploadEntry): UploadEntry => entry.id === id ?
      { id: id, job: entry.job, state: state } : entry);
  }

  private async uploadOne(job: UploadJob, control: TransferControl,
    progress: (value: number) => void): Promise<string> {
    const target = childPath(job.folder, job.name);
    const bytes = (done: number, total: number): void => { this.updateTransferBytes(done, total); };
    try {
      await this.service.upload(job.uri, target, false, control, progress, bytes);
      return job.name;
    } catch (error) {
      if (!(error instanceof ApiError) || error.status !== 409) {
        throw error as Error;
      }
    }
    await control.waitUntilForeground();
    const choice = await this.waitForConflict(job.name);
    control.check();
    if (choice === 'skip' || choice === 'cancel') {
      return '';
    }
    if (choice === 'replace') {
      await this.service.upload(job.uri, target, true, control, progress, bytes);
      return job.name;
    }
    for (let i = 2; i <= 100; i++) {
      const name = availableName(job.name, i);
      try {
        await this.service.upload(job.uri, childPath(job.folder, name), false, control, progress, bytes);
        return name;
      } catch (error) {
        if (!(error instanceof ApiError) || error.status !== 409) {
          throw error as Error;
        }
      }
    }
    throw new Error('可用的副本名称已用完。');
  }

  private async uploadFiles(uris: string[], folder: string): Promise<void> {
    const jobs = uris.map((uri: string): UploadJob => ({
      uri: uri, folder: folder, name: new fileUri.FileUri(uri).name
    }));
    await this.runUploads(jobs);
  }

  private async runUploads(jobs: UploadJob[], retryId?: number): Promise<void> {
    if (this.transfer || !jobs.length) {
      return;
    }
    this.conflictChoiceAll = '';
    const control = this.beginTransfer('正在准备上传');
    const entries = jobs.map((job: UploadJob): UploadEntry => ({
      id: ++this.sequence, job: job, state: '等待上传'
    }));
    this.uploadQueue = entries;
    let succeeded = 0;
    let failed = 0;
    let skipped = 0;
    try {
      await this.prepareBackground(control);
      for (let index = 0; index < entries.length && !control.cancelled; index++) {
        const entry = entries[index];
        const job = entry.job;
        const label = '上传 · ' + job.name;
        this.transferLabel = label;
        this.resetTransferBytes();
        this.updateUpload(entry.id, '上传中');
        let detail = '';
        let done = false;
        let retry: UploadJob | undefined;
        try {
          const finalName = await this.uploadOne(job, control, (progress: number) => {
            this.fraction = progress;
          });
          if (finalName) {
            succeeded++;
            done = true;
            detail = finalName === job.name ? '已上传' : '已另存为 ' + finalName;
          } else {
            skipped++;
            detail = '已跳过同名文件';
          }
        } catch (error) {
          if (control.cancelled) {
            break;
          }
          failed++;
          detail = this.explain(error as Error);
          retry = job;
        }
        this.updateUpload(entry.id, done ? '已完成' : retry ? '失败' : '已跳过');
        if (retryId !== undefined) {
          this.history = this.history.filter((row: HistoryRow): boolean => row.id !== retryId);
        }
        this.appendHistory(label, detail, done, undefined, retry);
      }
      if (succeeded && this.library === 'folder' && jobs.some((job: UploadJob) => job.folder === this.path)) {
        await this.load(this.path);
      }
      this.status = (control.cancelled ? '已取消剩余上传。' : '') + '已上传 ' + succeeded +
        ' 项，跳过 ' + skipped + ' 项，失败 ' + failed + ' 项。';
      if (succeeded || skipped || failed) {
        this.showTransferOutcome(failed > 0);
      }
    } finally {
      this.uploadQueue = [];
      this.conflictChoiceAll = '';
      this.endTransfer();
    }
  }

  private async retryUpload(row: HistoryRow): Promise<void> {
    if (!row.upload || this.transfer) {
      return;
    }
    let job = row.upload;
    try {
      const input = await fs.open(job.uri, fs.OpenMode.READ_ONLY);
      await fs.close(input);
    } catch {
      this.status = '本地文件的授权已失效，请重新选择“' + job.name + '”。';
      try {
        const options = new picker.DocumentSelectOptions();
        options.maxSelectNumber = 1;
        const selected = await this.makePicker().select(options);
        if (!selected.length) {
          return;
        }
        if (new fileUri.FileUri(selected[0]).name !== job.name) {
          this.status = '请选择原来的文件“' + job.name + '”。';
          return;
        }
        job = { uri: selected[0], name: job.name, folder: job.folder };
      } catch (error) {
        this.status = this.explain(error as Error);
        return;
      }
    }
    await this.runUploads([job], row.id);
  }

  private temporary(): string {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    return context.cacheDir + '/transfer-' + Date.now() + '-' + (++this.sequence);
  }

  private forgetTransferFailure(retryId?: number): void {
    if (retryId !== undefined) {
      this.history = this.history.filter((row: HistoryRow): boolean => row.id !== retryId);
    }
  }

  private async download(items: FileItem[], retryId?: number): Promise<void> {
    if (!items.length || this.transfer) {
      return;
    }
    this.closeSheet();
    const archive = items.length > 1 || items[0].directory;
    const name = items.length > 1 ? '文件空间.zip' : items[0].name + (archive ? '.zip' : '');
    const label = '下载 · ' + name;
    const control = this.beginTransfer('选择保存位置');
    let temp = '';
    let result: DownloadResult | undefined;
    let keepTemp = false;
    const deferCreate = deviceInfo.sdkApiVersion >= 23 &&
      canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection');
    let destination: fs.File | undefined;
    try {
      const direct = await this.authorizedDownloadTarget(name);
      let target = direct || await this.pickDownloadTarget(name, deferCreate);
      control.check();
      if (!target) {
        this.endTransfer();
        return;
      }
      if (!direct) {
        this.rememberDownloadFolder(target);
      }
      if (!direct && !deferCreate) {
        // Hold the picker-authorized descriptor across a lock or a background transition.
        destination = await fs.open(target, fs.OpenMode.WRITE_ONLY);
      }
      this.transferLabel = label;
      await this.prepareBackground(control);
      temp = await this.tempDocument(name);
      await this.service.download(items, temp, control, (progress: number) => { this.fraction = progress; },
        (done: number, total: number) => { this.updateTransferBytes(done, total); });
      result = { name: name, path: temp, uri: '', cachedUntil: Date.now() + 86400000 };
      keepTemp = true;
      control.check();
      let savedDirectly = false;
      if (direct) {
        try {
          await fs.moveFile(temp, new fileUri.FileUri(direct).path, 1);
          savedDirectly = true;
          result.path = '';
          keepTemp = false;
        } catch {
          target = '';
        }
      }
      if (!savedDirectly && !destination) {
        try {
          if (!target) {
            throw new Error('需要确认保存位置。');
          }
          destination = await fs.open(target, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE);
        } catch {
          await this.releaseBackground(control);
          this.transferLabel = '重新选择保存位置';
          this.transferSpeed = 0;
          await control.waitUntilForeground();
          target = await this.pickDownloadTarget(name, false);
          control.check();
          if (!target) {
            this.forgetTransferFailure(retryId);
            this.finishTransfer(label, '文件已下载，尚未保存。', false, items.slice(), undefined, result);
            return;
          }
          this.rememberDownloadFolder(target);
          destination = await fs.open(target, fs.OpenMode.WRITE_ONLY);
        }
      }
      if (destination) {
        await fs.copyFile(temp, destination.fd);
        await fs.close(destination);
        destination = undefined;
      }
      this.forgetTransferFailure(retryId);
      result.uri = target;
      if (this.transferBytes > 256 * 1024 * 1024) {
        result.path = '';
        keepTemp = false;
      }
      this.finishTransfer(label, '已保存到所选位置。', true, undefined, undefined, result);
      this.status = '已保存 ' + name;
      this.endSelection();
    } catch (error) {
      const detail = result ? '文件已下载，尚未保存。' + (control.cancelled ? '' : this.explain(error as Error)) :
        control.cancelled ? '已取消下载。' : this.explain(error as Error);
      if (!control.cancelled) {
        this.forgetTransferFailure(retryId);
      }
      this.finishTransfer(label, detail, false, control.cancelled && !result ? undefined : items.slice(), undefined, result);
      this.status = detail;
    } finally {
      if (destination) {
        await fs.close(destination).catch(() => {});
      }
      if (temp && !keepTemp) {
        await this.removeTempDocument(temp);
      }
    }
  }

  private async useDownloaded(row: HistoryRow, save: boolean): Promise<void> {
    const result = row.download;
    if (!result || this.toolBusy) {
      return;
    }
    this.toolBusy = true;
    try {
      const cached = result.cachedUntil > Date.now() && result.path && await fs.access(result.path).catch(() => false);
      const source = cached ? result.path : result.uri;
      if (!source) {
        this.status = '临时文件已清理，可重新下载。';
        return;
      }
      if (!save) {
        await this.systemFile(source, result.name, false);
        return;
      }
      const target = await this.pickDownloadTarget(result.name, false);
      if (!target || target === source) {
        return;
      }
      const input = await fs.open(source, fs.OpenMode.READ_ONLY);
      try {
        const output = await fs.open(target, fs.OpenMode.WRITE_ONLY);
        try {
          await fs.copyFile(input.fd, output.fd);
        } finally {
          await fs.close(output);
        }
      } finally {
        await fs.close(input);
      }
      this.rememberDownloadFolder(target);
      this.history = this.history.map((entry: HistoryRow): HistoryRow => entry.id !== row.id ? entry : {
        id: entry.id, label: entry.label, detail: '已保存到所选位置。', finished: true, date: entry.date,
        bytes: entry.bytes, download: { name: result.name, path: result.path, uri: target, cachedUntil: result.cachedUntil }
      });
      this.saveLibrary();
      this.transferGroup = 'completed';
      this.status = '已保存 ' + result.name;
    } catch {
      this.status = '无法访问本地文件。请在系统文件中打开，或重新下载。';
    } finally {
      this.toolBusy = false;
    }
  }

  private previewFormat(item: FileItem): string {
    if (item.size <= 1024 * 1024 && isText(item)) {
      return 'text';
    }
    if (item.size <= 32 * 1024 * 1024 && (item.mime === 'application/pdf' || /\.pdf$/i.test(item.name))) {
      return 'pdf';
    }
    if (item.size <= 20 * 1024 * 1024 && /\.(png|jpe?g|gif|webp|bmp|heic)$/i.test(item.name)) {
      return 'image';
    }
    return '';
  }

  private async tempDocument(filename: string): Promise<string> {
    const directory = this.temporary();
    await fs.mkdir(directory);
    const name = filename.replace(/[\/\\\u0000-\u001f]/g, '_');
    return directory + '/' + (name && name !== '.' && name !== '..' ? name : '文件');
  }

  private async removeTempDocument(path: string): Promise<void> {
    await fs.unlink(path).catch(() => {});
    await fs.rmdir(parentPath(path)).catch(() => {});
  }

  private async cleanOldDocuments(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const entries = await fs.listFile(context.cacheDir);
      for (const name of entries) {
        const stamp = /^transfer-(\d+)-\d+$/.exec(name);
        if (stamp && Date.now() - Number(stamp[1]) > 24 * 60 * 60 * 1000) {
          const path = context.cacheDir + '/' + name;
          if ((await fs.stat(path)).isDirectory()) {
            for (const file of await fs.listFile(path)) {
              await fs.unlink(path + '/' + file).catch(() => {});
            }
            await fs.rmdir(path).catch(() => {});
          } else {
            await fs.unlink(path).catch(() => {});
          }
        }
      }
    } catch {
      // The cache is optional and can also be reclaimed by the system.
    }
  }

  private async showPreview(item: FileItem): Promise<void> {
    if (this.transfer) {
      return;
    }
    this.closeSheet();
    if (this.tab === 'files') {
      this.previewBrowse = this.captureBrowse();
    }
    const ticket = ++this.previewSequence;
    this.active = item;
    this.title = item.name;
    this.preview = '正在加载…';
    this.previewTextReady = false;
    this.previewLine = 0;
    this.previewQuery = '';
    this.previewJump = '';
    this.previewNotice = '';
    this.sheet = 'preview';
    const format = this.previewFormat(item);
    if (!format) {
      this.preview = '此文件可下载，或交给手机上的其他应用打开。';
      return;
    }
    if (format === 'text') {
      try {
        const content = await this.service.previewText(item);
        if (ticket === this.previewSequence && this.sheet === 'preview') {
          this.preview = content || '空文件';
          this.editorOriginal = content;
          this.previewTextLines = content.split(/\r\n|\n|\r/);
          this.previewTextReady = true;
        }
      } catch (error) {
        if (ticket === this.previewSequence && this.sheet === 'preview') {
          this.preview = this.explain(error as Error);
        }
      }
      return;
    }
    const control = this.beginTransfer('加载预览 · ' + item.name);
    let temp = '';
    try {
      temp = await this.tempDocument(item.name);
      await this.service.download([item], temp, control, (progress: number) => { this.fraction = progress; });
      if (ticket !== this.previewSequence || this.sheet !== 'preview') {
        return;
      }
      if (format === 'pdf') {
        const position = this.pdfPositions.find((saved: PdfPosition): boolean =>
          saved.path === item.path && saved.modified === item.modified);
        const result = await this.pdfController.loadDocument(temp, undefined, position?.page ?? 0);
        if (ticket !== this.previewSequence || this.sheet !== 'preview') {
          this.pdfController.releaseDocument();
          return;
        }
        if (result !== pdfService.ParseResult.PARSE_SUCCESS) {
          this.pdfController.releaseDocument();
          this.preview = result === pdfService.ParseResult.PARSE_ERROR_PASSWORD ?
            '这份 PDF 需要密码，请使用其他应用打开。' : '无法预览这份 PDF，请使用其他应用打开。';
          return;
        }
        this.previewPdf = true;
      } else {
        this.previewUri = fileUri.getUriFromPath(temp);
      }
      this.previewPath = temp;
      temp = '';
    } catch (error) {
      if (ticket === this.previewSequence && this.sheet === 'preview') {
        this.preview = control.cancelled ? '已取消加载。' : this.explain(error as Error);
      }
    } finally {
      this.endTransfer();
      if (temp) {
        await this.removeTempDocument(temp);
      }
    }
  }

  private imagePreviewNeighbor(direction: number): FileItem | undefined {
    const images = this.visible().filter((item: FileItem): boolean => !item.directory && this.previewFormat(item) === 'image');
    const index = images.findIndex((item: FileItem): boolean => item.path === this.active?.path);
    return index >= 0 ? images[index + direction] : undefined;
  }

  private stepImagePreview(direction: number): void {
    const next = this.imagePreviewNeighbor(direction);
    if (next) {
      this.showPreview(next);
    }
  }

  private findPreviewLine(): void {
    const term = this.previewQuery.trim().toLowerCase();
    const lines = this.previewTextLines;
    if (!term) {
      return;
    }
    for (let offset = 1; offset <= lines.length; offset++) {
      const index = (this.previewLine + offset) % lines.length;
      if (lines[index].toLowerCase().includes(term)) {
        this.previewLine = index;
        this.previewNotice = '第 ' + (index + 1) + ' 行';
        return;
      }
    }
    this.previewNotice = '没有找到关键词';
  }

  private jumpPreviewLine(): void {
    const index = Number(this.previewJump) - 1;
    if (!Number.isInteger(index) || index < 0 || index >= this.previewTextLines.length) {
      this.previewNotice = '请输入有效行号';
      return;
    }
    this.previewLine = index;
    this.previewNotice = '第 ' + (index + 1) + ' 行';
  }

  @Builder
  textPreview() {
    Row({ space: 6 }) {
      TextInput({ text: this.previewQuery, placeholder: '查找关键词' }).height(38).layoutWeight(1)
        .enterKeyType(EnterKeyType.Search).onChange((word: string) => { this.previewQuery = word; })
        .onSubmit(() => { this.findPreviewLine(); })
      this.action('下一处', () => { this.findPreviewLine(); })
    }.width('100%')
    Row({ space: 6 }) {
      TextInput({ text: this.previewJump, placeholder: '行号' }).type(InputType.Number).height(38).layoutWeight(1)
        .onChange((value: string) => { this.previewJump = value; }).onSubmit(() => { this.jumpPreviewLine(); })
      this.action('跳转', () => { this.jumpPreviewLine(); })
      this.action('复制本行', () => { this.copyValue(this.previewTextLines[this.previewLine] ?? '', '已复制本行'); })
    }.width('100%')
    if (this.previewNotice) {
      Text(this.previewNotice).fontSize(12).fontColor(MUTED).width('100%')
    }
    Scroll() {
      Column({ space: 4 }) {
        ForEach(this.previewTextLines.slice(this.previewLine, this.previewLine + 80), (line: string, index: number) => {
          Row({ space: 8 }) {
            Text(String(this.previewLine + index + 1)).width(42).textAlign(TextAlign.End).fontSize(11).fontColor(MUTED)
            Text(line || ' ').fontFamily('monospace').fontSize(13).fontColor(INK).layoutWeight(1)
              .copyOption(CopyOptions.LocalDevice)
          }.width('100%').padding(4).backgroundColor(index === 0 ? PALE_BLUE : WHITE)
        }, (_line: string, index: number): string => String(this.previewLine + index))
      }.width('100%')
    }.height(244).width('100%').align(Alignment.TopStart)
    Row({ space: 6 }) {
      this.action('向上 80 行', () => { this.previewLine = Math.max(0, this.previewLine - 80); })
      this.action('向下 80 行', () => {
        this.previewLine = Math.min(this.previewTextLines.length - 1, this.previewLine + 80);
      })
      Text('共 ' + this.previewTextLines.length + ' 行').fontSize(12).fontColor(MUTED)
    }.width('100%')
  }
  private async systemFile(path: string, name: string, share: boolean): Promise<void> {
    const uri = path.startsWith('file://') ? path : fileUri.getUriFromPath(path);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const suffix = name.match(/\.[\w-]{1,12}$/)?.[0] ?? '';
    let type = 'general.file';
    if (suffix) {
      try {
        const matched = uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(suffix);
        if (matched && !matched.startsWith('flex.')) {
          type = matched;
        }
      } catch {
        // Unknown formats can still be shared as files.
      }
    }
    if (share) {
      const data = new systemShare.SharedData({ utd: type, uri: uri, title: name });
      const panel = new systemShare.ShareController(data);
      await panel.show(context, { selectionMode: systemShare.SelectionMode.SINGLE });
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData', uri: uri,
      flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
      parameters: { 'ohos.ability.params.showDefaultPicker': true }
    };
    if (type !== 'general.file') {
      want.type = type;
    }
    await context.startAbility(want);
  }

  private async openWith(item: FileItem, share: boolean = false): Promise<void> {
    if (item.directory || this.transfer) {
      return;
    }
    const reusable = this.sheet === 'preview' && this.active?.path === item.path ? this.previewPath : '';
    if (reusable) { this.previewHandedOff = true; }
    this.closeSheet();
    const control = this.beginTransfer((share ? '准备分享 · ' : '正在准备 · ') + item.name);
    let path = reusable;
    let handedOff = false;
    try {
      if (!path) {
        const local = this.offlineFiles.find((entry: OfflineEntry): boolean =>
          entry.file.path === item.path && entry.file.modified === item.modified && entry.bytes === item.size);
        if (local && this.offlineStore) {
          const cached = this.offlineStore.path(local);
          if (await fs.access(cached).catch(() => false)) {
            await this.systemFile(cached, item.name, share);
            return;
          }
        }
        path = await this.tempDocument(item.name);
        await this.service.download([item], path, control, (progress: number) => { this.fraction = progress; });
      }
      control.check();
      await this.systemFile(path, item.name, share);
      handedOff = true;
    } catch (error) {
      this.status = control.cancelled ? '已取消。' : this.explain(error as Error);
    } finally {
      this.endTransfer();
      if (path && !handedOff) {
        await this.removeTempDocument(path);
      }
    }
  }

  private async saveOffline(item: FileItem, retryId?: number): Promise<void> {
    const store = this.offlineStore;
    if (!store || item.directory || this.transfer) {
      return;
    }
    this.closeSheet();
    const control = this.beginTransfer('保存离线 · ' + item.name);
    let pending: OfflineEntry | undefined;
    try {
      await this.prepareBackground(control);
      pending = await store.prepare(item);
      await this.service.download([item], store.path(pending), control, (progress: number) => {
        this.fraction = progress;
      }, (done: number, total: number) => { this.updateTransferBytes(done, total); });
      control.check();
      this.offlineFiles = await store.save(pending);
      pending = undefined;
      this.forgetTransferFailure(retryId);
      this.finishTransfer('保存离线 · ' + item.name, '已保存到本机', true);
      this.status = '已保存离线文件。';
    } catch (error) {
      const message = control.cancelled ? '已取消保存。' : this.explain(error as Error);
      if (!control.cancelled) {
        this.forgetTransferFailure(retryId);
      }
      this.finishTransfer('保存离线 · ' + item.name, message, false, undefined, control.cancelled ? undefined : item);
      this.status = message;
    } finally {
      if (pending) {
        await store.discard(pending);
      }
    }
  }

  private async openOffline(entry: OfflineEntry, share: boolean = false): Promise<void> {
    const store = this.offlineStore;
    if (!store) {
      return;
    }
    try {
      const path = store.path(entry);
      if (!await fs.access(path)) {
        this.status = '本地副本已丢失，可重新保存离线。';
        return;
      }
      await this.systemFile(path, entry.file.name, share);
    } catch (error) {
      this.status = this.explain(error as Error);
    }
  }

  private async removeOffline(): Promise<void> {
    const entry = this.offlineTarget;
    const store = this.offlineStore;
    if (!store || !entry || this.toolBusy) {
      return;
    }
    if (this.transfer) {
      this.toolNote = '请等待当前传输结束再移除副本。';
      return;
    }
    this.toolBusy = true;
    try {
      this.offlineFiles = await store.remove(entry);
      this.toolBusy = false;
      this.closeSheet();
      this.status = '已移除本机副本。';
    } catch (error) {
      this.toolNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private copyValue(text: string, message: string): void {
    const value = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(value).then(() => {
      this.status = message;
      if (this.sheet) { this.toolNote = message; }
    }).catch(() => {
      this.status = '无法复制到剪贴板。';
      if (this.sheet) { this.toolNote = this.status; }
    });
  }

  private copyName(item: FileItem): void {
    this.copyValue(item.name, '已复制文件名。');
  }

  private beginTool(kind: string, title: string): void {
    this.sheet = kind;
    this.title = title;
    this.toolNote = '';
    this.hashA = '';
    this.hashB = '';
  }

  private async checkFileContent(items: FileItem[]): Promise<void> {
    if (!items.length || items.some((item: FileItem) => item.directory) || this.toolBusy) {
      return;
    }
    this.compareItems = items;
    this.beginTool('checksum', items.length === 2 ? '文件内容比对' : 'SHA-256 校验');
    this.toolBusy = true;
    try {
      this.hashA = await this.service.sha256(items[0]);
      if (items.length === 2) {
        this.hashB = await this.service.sha256(items[1]);
        this.toolNote = this.hashA === this.hashB ? '两个文件的内容一致。' : '两个文件的内容不同。';
      }
    } catch (error) {
      this.toolNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private openBatchRename(): void {
    const items = this.visible().filter((item: FileItem) => this.selection.includes(item.path));
    if (items.length < 2 || items.some((item: FileItem) => item.directory)) {
      this.status = '请选择至少两个文件。';
      return;
    }
    this.renameItems = items;
    this.renamePrefix = '';
    this.numberRenames = false;
    this.renamePreview = [];
    this.beginTool('batch-rename', '批量重命名');
  }

  private canBatchRename(): boolean {
    const items = this.chosen();
    return items.length >= 2 && !items.some((item: FileItem) => item.directory);
  }

  private canCompare(): boolean {
    const items = this.chosen();
    return items.length === 2 && !items.some((item: FileItem) => item.directory);
  }

  private planRenames(): void {
    try {
      this.renamePreview = buildRenames(this.renameItems, this.renamePrefix, this.numberRenames);
      this.toolNote = this.renamePreview.length ? '' : '没有需要修改的名称。';
    } catch (error) {
      this.renamePreview = [];
      this.toolNote = this.explain(error as Error);
    }
  }

  private async applyRenames(): Promise<void> {
    const moves = this.renamePreview;
    if (!moves.length || this.toolBusy) {
      return;
    }
    this.toolBusy = true;
    let submitted = false;
    try {
      const folders = new Map<string, Map<string, string>>();
      for (const move of moves) {
        const parent = parentPath(move.item.path);
        if (!folders.has(parent)) {
          const existing = await this.service.list(parent);
          const listed = new Map<string, string>();
          existing.forEach((item: FileItem) => { listed.set(item.name.toLowerCase(), item.path); });
          folders.set(parent, listed);
        }
        const names = folders.get(parent);
        const occupant = names?.get(move.name.toLowerCase());
        if (occupant && occupant !== move.item.path) {
          throw new Error('目标目录已存在“' + move.name + '”。');
        }
        names?.set(move.name.toLowerCase(), move.path);
      }
      submitted = true;
      await this.service.move(moves.map((move: RenameTarget) => move.item),
        moves.map((move: RenameTarget) => move.path), 'rename');
      for (const move of moves) {
        this.relocateLocal(move.item, move.path);
      }
      this.toolBusy = false;
      this.closeSheet();
      await this.refreshView();
      this.endSelection();
      this.status = '已重命名 ' + moves.length + ' 个文件。';
    } catch (error) {
      if (submitted) {
        await this.refreshView();
        this.endSelection();
        this.renamePreview = [];
      }
      this.toolNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private showStatistics(): void {
    this.directorySummary = summarize(this.files);
    this.beginTool('statistics', '当前目录统计');
  }

  private async exportCsv(): Promise<void> {
    if (this.toolBusy) {
      return;
    }
    const items = this.visible();
    if (!items.length) {
      this.status = '当前没有可导出的文件。';
      return;
    }
    this.closeSheet();
    this.toolBusy = true;
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = ['文件清单.csv'];
      const targets = await this.makePicker().save(options);
      if (!targets.length) {
        return;
      }
      const bytes = new util.TextEncoder().encodeInto(fileCsv(items)).buffer;
      const output = await fs.open(targets[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        let offset = 0;
        while (offset < bytes.byteLength) {
          const count = await fs.write(output.fd, bytes.slice(offset));
          if (count <= 0) {
            throw new Error('写入清单失败。');
          }
          offset += count;
        }
      } finally {
        await fs.close(output);
      }
      this.status = '已导出 ' + items.length + ' 项 CSV 清单。';
    } catch (error) {
      this.status = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private createClipboardText(): void {
    this.textDestination = this.path;
    this.pastedText = '';
    this.field = '剪贴板.txt';
    this.beginTool('paste-file', '粘贴文字创建文件');
  }

  private async pasteIntoFile(): Promise<void> {
    const ticket = this.toolTicket;
    try {
      const value = (await pasteboard.getSystemPasteboard().getData()).getPrimaryText();
      if (this.sheet === 'paste-file' && ticket === this.toolTicket) {
        if (!value) {
          this.toolNote = '剪贴板里没有文本。';
        } else if (value.length > 500000) {
          this.toolNote = '剪贴板文本过长，请分段保存。';
        } else {
          this.pastedText = value;
          this.toolNote = '';
        }
      }
    } catch (error) {
      this.toolNote = this.explain(error as Error);
    }
  }

  private async savePastedText(): Promise<void> {
    const name = this.field.trim();
    if (!validName(name) || this.pastedText.length === 0 || this.pastedText.length > 500000) {
      this.toolNote = '请输入有效的文件名和文本。';
      return;
    }
    this.toolBusy = true;
    try {
      await this.service.createFile(childPath(this.textDestination, name), this.pastedText);
      this.toolBusy = false;
      this.closeSheet();
      this.pastedText = '';
      await this.load(this.textDestination);
      this.status = '已创建 ' + name;
    } catch (error) {
      this.toolNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  @Builder
  action(text: string, run: () => void, primary: boolean = false) {
    Button(text).type(ButtonType.Normal).fontSize(14).fontWeight(FontWeight.Medium)
      .fontColor(primary ? WHITE : BLUE).backgroundColor(primary ? BLUE : PALE_BLUE)
      .borderRadius(13).height(44).padding({ left: 14, right: 14 }).onClick(run)
  }

  private folderLabel(): string {
    if (this.library === 'favorites') {
      return '收藏';
    }
    if (this.library === 'recent') {
      return '最近访问';
    }
    if (this.library === 'search') {
      return '搜索结果';
    }
    return this.path === '/' ? '全部文件' : this.path.replace(/\/+$/, '').split('/').pop() ?? '全部文件';
  }

  private allVisibleSelected(): boolean {
    const visible = this.visible();
    return visible.length > 0 && visible.every((item: FileItem): boolean => this.selection.includes(item.path));
  }

  private sortBy(column: string): void {
    if (this.library === 'recent') {
      return;
    }
    this.reversed = this.sort === column && !this.reversed;
    this.sort = column;
    this.saveLibrary();
  }

  private selectVisible(): void {
    const paths = this.visible().map((item: FileItem): string => item.path);
    if (this.allVisibleSelected()) {
      this.selection = this.selection.filter((path: string): boolean => !paths.includes(path));
    } else {
      this.selection = Array.from(new Set([...this.selection, ...paths]));
    }
  }

  private itemIcon(item: FileItem): Resource {
    if (item.directory) {
      return $r('app.media.ui_folder');
    }
    if (/\.(js|ts|py|json|ya?ml|xml|toml|css|html|sh)$/i.test(item.name)) {
      return $r('app.media.ui_code');
    }
    const kind = fileType(item);
    if (kind === '图片') {
      return $r('app.media.ui_image');
    }
    if (kind === '视频' || kind === '音频') {
      return $r('app.media.ui_media');
    }
    return kind === '压缩包' ? $r('app.media.ui_archive') : $r('app.media.ui_doc');
  }

  private backFromSettings(): void {
    this.settingsPage = this.settingsPage === 'home' ? '' : 'home';
  }

  private startShare(item: FileItem): void {
    this.active = item;
    this.createdShare = undefined;
    this.shareNote = '';
    this.shareDays = 7;
    this.title = '创建分享链接';
    this.sheet = 'share-create';
  }

  private async createLink(): Promise<void> {
    if (!this.active || this.toolBusy || this.createdShare) {
      return;
    }
    this.toolBusy = true;
    this.shareNote = '';
    try {
      this.createdShare = await this.service.createShare(this.active, this.shareDays);
    } catch (error) {
      this.shareNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private async loadShareLinks(): Promise<void> {
    if (this.toolBusy) {
      return;
    }
    this.toolBusy = true;
    this.shareNote = '';
    try {
      this.shareLinks = await this.service.listShares();
    } catch (error) {
      this.shareNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private async revokeLink(): Promise<void> {
    const link = this.revokeTarget;
    if (!link || this.toolBusy) {
      return;
    }
    this.toolBusy = true;
    this.shareNote = '';
    try {
      await this.service.revokeShare(link.hash);
      this.shareLinks = this.shareLinks.filter((entry: ShareLink): boolean => entry.hash !== link.hash);
      this.closeShareConfirm();
    } catch (error) {
      this.shareNote = this.explain(error as Error);
    } finally {
      this.toolBusy = false;
    }
  }

  private closeShareConfirm(): void {
    this.revokeTarget = undefined;
    this.sheet = '';
  }

  private shareExpiry(share: ShareLink): string {
    const expires = share.expire ?? 0;
    return expires > 0 ? (expires * 1000 <= Date.now() ? '已过期 · ' : '有效至 ') +
      new Date(expires * 1000).toLocaleString('zh-CN') : '长期有效';
  }

  @Builder
  sharesSettings() {
    if (this.toolBusy) {
      LoadingProgress().width(28).height(28).color(BLUE)
    } else {
      this.action('刷新链接', () => { this.loadShareLinks(); })
    }
    if (this.shareNote) {
      Text(this.shareNote).fontSize(13).fontColor('#8E3725').width('100%')
    } else if (!this.toolBusy && !this.shareLinks.length) {
      Text('暂无分享链接').fontSize(14).fontColor(MUTED).width('100%')
    }
    ForEach(this.shareLinks, (link: ShareLink) => {
      Column({ space: 7 }) {
        Text(link.path || link.hash).fontSize(14).fontColor(INK).width('100%')
        Text(this.shareExpiry(link)).fontSize(12).fontColor(MUTED).width('100%')
        Row({ space: 8 }) {
          this.action('复制链接', () => { this.copyValue(this.service.shareUrl(link), '已复制分享链接'); })
          if (link.canEditShare) {
            this.action('撤销', () => {
              this.revokeTarget = link; this.shareNote = ''; this.title = '撤销分享链接？'; this.sheet = 'share-revoke';
            })
          }
        }.width('100%')
      }.padding(10).width('100%').backgroundColor(WHITE).borderRadius(10)
    }, (link: ShareLink): string => link.hash)
  }

  @Builder
  loginScreen() {
    Scroll() {
      Column({ space: 12 }) {
        Row({ space: 10 }) {
          Image($r('app.media.ui_brand')).width(40).height(40)
          Text('登录文件空间').fontSize(27).fontWeight(FontWeight.Bold).fontColor(INK)
        }.width('100%').margin({ bottom: 16 })
        TextInput({ placeholder: '服务器地址', text: this.addressInput }).height(51).borderRadius(12)
          .type(InputType.URL).backgroundColor(WHITE).fontColor(INK).border({ width: 1, color: LINE })
          .enabled(!this.busy && !this.testing).onChange((value: string) => {
            this.addressInput = value; this.status = ''; this.testPassed = false;
          })
        TextInput({ placeholder: '账号', text: this.username }).height(51).borderRadius(12)
          .backgroundColor(WHITE).fontColor(INK).border({ width: 1, color: LINE })
          .enabled(!this.busy && !this.testing).onChange((value: string) => {
            this.username = value; this.status = ''; this.testPassed = false;
          })
        TextInput({ placeholder: '密码', text: this.password }).type(InputType.Password)
          .height(51).borderRadius(12).backgroundColor(WHITE).fontColor(INK).border({ width: 1, color: LINE })
          .enabled(!this.busy && !this.testing).onChange((value: string) => {
            this.password = value; this.status = ''; this.testPassed = false;
          })
        if (this.showOtp) {
          TextInput({ placeholder: '双重验证码（如已启用）', text: this.otp }).type(InputType.Number)
            .height(51).backgroundColor(WHITE).fontColor(INK).borderRadius(12)
            .onChange((value: string) => { this.otp = value; })
        }
        Row({ space: 10 }) {
          Button(this.testing ? '测试中…' : '测试连接').layoutWeight(1).height(46).borderRadius(12)
            .fontColor(BLUE).backgroundColor(PALE_BLUE)
            .enabled(!this.busy && !this.testing && !!this.addressInput.trim() && !!this.username.trim() && !!this.password)
            .onClick(() => { this.testConnection(); })
          Button(this.busy ? '登录中…' : '登录').layoutWeight(1).height(46).borderRadius(12)
            .backgroundColor(BLUE)
            .enabled(!this.busy && !this.testing && !!this.addressInput.trim() && !!this.username.trim() && !!this.password)
            .onClick(() => { this.signIn(); })
        }.width('100%').margin({ top: 5 })
        if (this.status) {
          Text(this.status).fontSize(13).fontColor(this.testPassed ? '#117653' : '#9D402F').width('100%')
        }
        if (this.serverOrigin && this.pendingUpdate) {
          this.action('打开更新包', () => { this.openUpdate(); })
        }
      }.width('100%').constraintSize({ maxWidth: 460 }).padding({ left: 23, right: 23, top: 42, bottom: 28 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  iconButton(icon: Resource, label: string, run: () => void, active: boolean = false) {
    Button() {
      Image(icon).width(20).height(20)
    }.type(ButtonType.Normal).height(40).width(40).padding(0).borderRadius(11)
      .backgroundColor(active ? PALE_BLUE : PAPER).accessibilityText(label).onClick(run)
  }

  @Builder
  toolButton(icon: Resource, label: string, run: () => void, primary: boolean = false) {
    Button() {
      Row({ space: 7 }) {
        Image(icon).width(19).height(19)
        Text(label).fontSize(13).fontWeight(FontWeight.Medium).fontColor(primary ? WHITE : INK).maxLines(1)
      }
    }.type(ButtonType.Normal).height(42).padding({ left: 10, right: 10 }).borderRadius(11).clip(true)
      .backgroundColor(primary ? BLUE : WHITE).border({ color: primary ? BLUE : LINE, width: 1 })
      .accessibilityText(label).onClick(run)
  }

  @Builder
  heading() {
    Column({ space: 7 }) {
      Row({ space: 12 }) {
        if (this.tab === 'files') {
          this.iconButton($r('app.media.ui_menu'), '目录工具', () => { this.beginTool('directory-tools', '列表工具'); })
        } else if (this.tab === 'offline') {
          this.action('返回', () => { this.tab = 'files'; })
        }
        if (this.tab === 'files') {
          Row({ space: 7 }) {
            Image($r('app.media.ui_brand')).width(29).height(29)
            Text('文件空间').fontSize(20).fontWeight(FontWeight.Bold).fontColor(INK)
          }.layoutWeight(1)
        } else {
          Text(this.tab === 'offline' ? '离线文件' : '传输中心')
            .fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1)
        }
        this.iconButton($r('app.media.ui_settings'), '设置', () => { this.settingsPage = 'home'; },
          !!this.pendingUpdate)
      }.width('100%').height(42)
      if (this.tab === 'files') {
        Row({ space: 9 }) {
          Image($r('app.media.ui_search')).width(18).height(18)
          TextInput({ placeholder: this.library === 'folder' ? '搜索当前文件夹' :
            this.library === 'search' ? '搜索全部文件' : '搜索当前列表', text: this.filter }).height(40).layoutWeight(1)
            .backgroundColor(Color.Transparent).fontColor(INK).padding(0)
            .enterKeyType(EnterKeyType.Search).onChange((value: string) => { this.filter = value; })
            .onSubmit(() => { if (this.library === 'search') { this.searchEverywhere(this.filter); } })
        }.width('100%').height(42).padding({ left: 13, right: 12 }).borderRadius(15).backgroundColor(PAPER)
      }
    }.width('100%').backgroundColor(WHITE).padding({ left: 13, right: 13, top: 7, bottom: 9 })
      .border({ width: { bottom: 1 }, color: LINE })
  }

  @Builder
  fileHeader() {
    Column({ space: 9 }) {
      Row({ space: 6 }) {
        Text(this.folderLabel()).fontSize(22).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        this.iconButton(this.grid ? $r('app.media.ui_grid') : $r('app.media.ui_list'),
          this.grid ? '网格视图，切换为列表' : '列表视图，切换为网格',
          () => { this.grid = !this.grid; this.saveLibrary(); })
        this.iconButton($r('app.media.ui_filter'), '按文件类型筛选', () => {
          this.title = '文件类型'; this.sheet = 'type';
        }, this.kind !== '全部' || this.modifiedDays > 0 || this.minimumBytes > 0)
        this.iconButton($r('app.media.ui_refresh'), '刷新', () => { this.refreshView(); })
      }.width('100%')
      if (this.library === 'search' || (this.library === 'folder' && this.filter.trim())) {
        Row({ space: 7 }) {
          this.action('当前文件夹', () => { this.searchCurrentFolder(); }, this.library === 'folder')
          this.action('全部文件', () => { this.searchEverywhere(this.filter); }, this.library === 'search')
          Blank()
        }.width('100%')
      } else if (this.filter.trim()) {
        Row({ space: 8 }) {
          Text('当前结果 ' + this.visible().length + ' 项').fontSize(12).fontColor(MUTED).layoutWeight(1)
          this.action('搜索全部文件', () => { this.searchEverywhere(this.filter); })
        }.width('100%')
      }
      if (this.library === 'search') {
        Row({ space: 7 }) {
          this.action(this.searchScope ? '已限定目录' : '限定目录', () => {
            this.searchScopeInput = this.searchScope || this.path;
            this.title = '搜索目录'; this.sheet = 'search-scope';
          }, !!this.searchScope)
          this.action('类型与时间', () => { this.title = '筛选搜索结果'; this.sheet = 'type'; })
        }.width('100%')
      }
      if (!this.filter.trim() && this.library === 'folder' && this.recentSearches.length) {
        this.action('最近搜索', () => { this.title = '最近搜索'; this.sheet = 'recent-searches'; })
      }
      if (this.library === 'folder' && !this.filter.trim() && this.pinnedFolders.length) {
        Scroll() {
          Row({ space: 7 }) {
            ForEach(this.pinnedFolders, (folder: FileItem) => {
              Button(folder.name).height(34).fontSize(13).fontColor(BLUE).backgroundColor(PALE_BLUE)
                .accessibilityText('快捷目录 ' + folder.path)
                .onClick(() => { this.browse(folder.path); })
                .gesture(LongPressGesture().onAction(() => { this.showDetails(folder); }))
            }, (folder: FileItem): string => folder.path)
          }
        }.width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
      }
      if (this.kind !== '全部') {
        Button(this.kind + '  ×').fontSize(12).fontColor(BLUE).height(32).backgroundColor(PALE_BLUE)
          .accessibilityText('清除' + this.kind + '筛选')
          .onClick(() => { this.kind = '全部'; this.endSelection(); })
      }
      if (this.modifiedDays || this.minimumBytes) {
        Row({ space: 6 }) {
          if (this.modifiedDays) {
            Button('最近 ' + this.modifiedDays + ' 天 ×').fontSize(12).fontColor(BLUE).height(32).backgroundColor(PALE_BLUE)
              .accessibilityText('清除修改时间筛选')
              .onClick(() => { this.modifiedDays = 0; this.endSelection(); })
          }
          if (this.minimumBytes) {
            Button('大于等于 ' + sizeLabel(this.minimumBytes) + ' ×').fontSize(12).fontColor(BLUE)
              .height(32).backgroundColor(PALE_BLUE).accessibilityText('清除大小筛选')
              .onClick(() => { this.minimumBytes = 0; this.endSelection(); })
          }
        }.width('100%')
      }
      if (!this.selecting && this.library === 'folder') {
        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(7) } }) {
          this.toolButton($r('app.media.ui_upload'), '上传', () => { this.selectUploads(); }, true)
          this.toolButton($r('app.media.ui_folder_add'), '新建文件夹', () => { this.showForm('new', '新建文件夹'); })
          this.toolButton($r('app.media.ui_file_add'), '新建文件', () => { this.showForm('new-file', '新建文件', '新建文本.txt'); })
        }.width('100%')
      }
      if (this.library === 'folder' && this.path !== '/') {
        Scroll() {
          Row({ space: 4 }) {
            Image($r('app.media.ui_folder')).width(19).height(19)
            ForEach(breadcrumbs('全部文件', this.path), (crumb: Breadcrumb) => {
              Button(crumb.name + (crumb.path === this.path ? '' : '  ›')).height(35).fontSize(12)
                .fontColor(crumb.path === this.path ? INK : BLUE).backgroundColor(WHITE)
                .padding({ left: 5, right: 5 }).onClick(() => { this.browse(crumb.path); })
            }, (crumb: Breadcrumb): string => crumb.path)
          }
        }.width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
      }
      Row({ space: FILE_COLUMN_GAP }) {
        if (this.selecting) {
          this.selectBox(this.allVisibleSelected(), '全选当前结果', () => { this.selectVisible(); })
        }
        if (this.grid) {
          if (this.library === 'recent') {
            Text('按访问顺序').fontSize(12).fontColor(MUTED).height(38).layoutWeight(1)
          } else {
            Text(this.sort + '排序').fontSize(12).fontColor(MUTED).height(38).layoutWeight(1)
              .onClick(() => { this.title = '排序'; this.sheet = 'sort'; })
          }
        } else {
          Row().width(FILE_ICON_WIDTH)
          if (this.library === 'recent') {
            Text('名称').fontSize(12).fontColor(MUTED).layoutWeight(1).height(38)
            Text('大小').width(FILE_SIZE_WIDTH).fontSize(12).fontColor(MUTED).height(38).textAlign(TextAlign.End)
          } else {
            Text('名称' + (this.sort === '名称' ? (this.reversed ? ' ↓' : ' ↑') : ''))
              .fontSize(12).fontColor(MUTED).layoutWeight(1).height(38)
              .accessibilityText('按名称排序').onClick(() => { this.sortBy('名称'); })
            Text('大小' + (this.sort === '大小' ? (this.reversed ? ' ↑' : ' ↓') : ''))
              .width(FILE_SIZE_WIDTH).fontSize(12).fontColor(MUTED).height(38).textAlign(TextAlign.End)
              .accessibilityText('按大小排序').onClick(() => { this.sortBy('大小'); })
          }
        }
        Button(this.selecting ? '完成' : '选择').height(34).fontSize(11).fontColor(BLUE)
          .width(FILE_MENU_WIDTH + 4).padding(0).backgroundColor(Color.Transparent)
          .onClick(() => { if (this.selecting) { this.endSelection(); } else { this.selecting = true; } })
      }.width('100%').height(38).padding({ right: 3 }).borderRadius(9).backgroundColor(PAPER)
    }.width('100%').padding({ left: 12, right: 12, top: 12, bottom: 4 })
  }

  @Builder
  selectBox(checked: boolean, label: string, run: () => void) {
    Button() {
      Stack() {
        if (checked) {
          Image($r('app.media.ui_check')).width(15).height(15)
        }
      }.width(16).height(16).borderRadius(4)
        .backgroundColor(checked ? BLUE : WHITE).border({ width: 1, color: checked ? BLUE : '#9AACC0' })
    }.type(ButtonType.Normal).width(FILE_SELECT_WIDTH).height(40).padding(0)
      .backgroundColor(Color.Transparent).accessibilityText(label).onClick(run)
  }

  @Builder
  fileIcon(item: FileItem) {
    Stack() {
      Image(this.itemIcon(item)).width(22).height(22)
    }.width(FILE_ICON_WIDTH).height(34).borderRadius(9).backgroundColor(PAPER).onClick(() => { this.openItem(item); })
  }

  @Builder
  gridCard(item: FileItem) {
    Column({ space: 6 }) {
      Row() {
        this.fileIcon(item)
        Blank()
        if (this.selecting) {
          this.selectBox(this.selection.includes(item.path), '选择 ' + item.name, () => { this.toggle(item); })
        }
      }.width('100%')
      this.fileName(item)
      if (this.library === 'search') {
        this.searchResultPath(item)
      }
      Row() {
        Text(item.directory ? '文件夹' : sizeLabel(item.size)).fontSize(12).fontColor(MUTED).layoutWeight(1)
        Button() {
          Image($r('app.media.ui_more')).width(17).height(17)
        }.height(37).width(37).padding(0)
          .backgroundColor(Color.Transparent).accessibilityText(item.name + ' 的操作')
          .onClick(() => { this.showDetails(item); })
      }.width('100%')
    }.width('100%').height(this.library === 'search' ? 152 : 132).padding({ left: 10, right: 8, top: 7, bottom: 6 })
      .backgroundColor(this.selection.includes(item.path) ? PALE_BLUE : '#F4F8FD').borderRadius(15)
      .gesture(LongPressGesture().onAction(() => { this.toggle(item); }))
  }

  @Builder
  fileName(item: FileItem) {
    Row({ space: 0 }) {
      Text(nameParts(item.name)[0]).fontSize(14).fontWeight(FontWeight.Medium).fontColor(INK)
        .maxLines(2).flexShrink(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (nameParts(item.name)[1]) {
        Text(nameParts(item.name)[1]).fontSize(12).fontColor(MUTED).maxLines(1)
      }
    }.width('100%').accessibilityText(item.name).onClick(() => { this.openItem(item); })
  }

  @Builder
  searchResultPath(item: FileItem) {
    Button(parentPath(item.path)).type(ButtonType.Normal).width('100%').height(26).padding(0)
      .fontSize(12).fontColor(BLUE).backgroundColor(Color.Transparent).align(Alignment.Start)
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .accessibilityText('打开所在目录 ' + parentPath(item.path))
      .onClick(() => { this.browse(parentPath(item.path)); })
  }

  @Builder
  fileRow(item: FileItem) {
    Row({ space: FILE_COLUMN_GAP }) {
      if (this.selecting) {
        this.selectBox(this.selection.includes(item.path), '选择 ' + item.name, () => { this.toggle(item); })
      }
      this.fileIcon(item)
      Column({ space: 4 }) {
        this.fileName(item)
        if (this.library === 'search') {
          this.searchResultPath(item)
        } else if (this.library !== 'folder') {
          Text(parentPath(item.path)).fontSize(11).fontColor(MUTED).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        }
      }.layoutWeight(1).gesture(LongPressGesture().onAction(() => { this.toggle(item); }))
      Text(item.directory ? '—' : sizeLabel(item.size)).width(FILE_SIZE_WIDTH).fontSize(11).fontColor(MUTED)
        .textAlign(TextAlign.End).maxLines(1)
      Button() {
        Image($r('app.media.ui_more')).width(17).height(17)
      }.width(FILE_MENU_WIDTH).height(42).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText(item.name + ' 的操作').onClick(() => { this.showDetails(item); })
    }.width('100%').constraintSize({ minHeight: 55 }).padding({ left: 0, right: 3, top: 5, bottom: 5 })
      .backgroundColor(this.selection.includes(item.path) ? PALE_BLUE : WHITE)
  }

  @Builder
  fileScreen() {
    Column() {
      this.fileHeader()
      if (this.folderError || (this.library === 'folder' && this.cachedListing)) {
        Row({ space: 8 }) {
          Column({ space: 4 }) {
            if (this.folderError) {
              Text(this.folderError).fontSize(13).fontColor(INK).width('100%')
            }
            if (this.library === 'folder' && this.cachedListing) {
              Text('本机缓存 · 文件列表可能有变化').fontSize(12).fontColor(MUTED).width('100%')
            }
          }.layoutWeight(1)
          this.action('重试', () => {
            if (!this.failedPath || this.failedPath === this.path) {
              this.refreshView();
            } else {
              this.browse(this.failedPath);
            }
          })
        }.width('100%').padding({ left: 13, right: 13, top: 4, bottom: 4 }).backgroundColor(PALE_BLUE)
      } else if (this.busy && !this.itemsInView().length) {
        LoadingProgress().width(32).height(32).color(BLUE).margin({ top: 18 })
      } else if (!this.visible().length) {
        Text(this.filter || this.kind !== '全部' || this.modifiedDays || this.minimumBytes ? '没有匹配的文件' :
          this.library === 'favorites' ? '还没有收藏的文件' : this.library === 'recent' ?
          '还没有访问记录' : '此文件夹为空').fontColor(MUTED).fontSize(15)
          .margin({ top: 32, bottom: 20 })
        if (this.library === 'folder' && !this.filter && this.kind === '全部' &&
          !this.modifiedDays && !this.minimumBytes) {
          this.action('上传文件', () => { this.selectUploads(); }, true)
        }
      }
      Stack({ alignContent: Alignment.BottomEnd }) {
        Refresh({ refreshing: $$this.refreshing }) {
          if (this.grid) {
            Grid(this.gridScroller) {
              ForEach(this.visible(), (item: FileItem) => {
                GridItem() { this.gridCard(item) }
              }, (item: FileItem): string => item.path + '|' + item.modified + '|' + item.size)
            }.width('100%').height('100%').columnsTemplate('1fr 1fr').columnsGap(10).rowsGap(10)
              .onScrollStop(() => { this.saveFolderPosition(); })
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
              .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
          } else {
            List({ scroller: this.listScroller }) {
              ForEach(this.visible(), (item: FileItem) => {
                ListItem() { this.fileRow(item) }
              }, (item: FileItem): string => item.path + '|' + item.modified + '|' + item.size)
            }.width('100%').height('100%')
              .onScrollStop(() => { this.saveFolderPosition(); })
              .divider({ strokeWidth: 1, color: LINE, startMargin: 58, endMargin: 10 })
              .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
              .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
          }
        }.width('100%').height('100%').onRefreshing(() => { this.refreshView(); })
      }.layoutWeight(1).width('100%').padding({ left: 12, right: 12, bottom: 8 })
    }.width('100%').layoutWeight(1).backgroundColor(WHITE).borderRadius(16).clip(true)
      .border({ width: 1, color: LINE })
  }

  @Builder
  transferStatus() {
    Column({ space: 7 }) {
      Row({ space: 10 }) {
        Text(this.transferLabel).fontSize(13).fontColor(INK).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button('取消').fontSize(12).height(30).fontColor(BLUE).backgroundColor(WHITE)
          .onClick(() => { this.cancelTransfer(); })
      }.width('100%')
      if (this.transferTotal > 0 || this.fraction > 0) {
        Progress({ value: this.transferPercent(), total: 100, type: ProgressType.Linear }).color(BLUE)
          .backgroundColor(LINE).width('100%')
      }
      Text(this.transferMetrics()).fontSize(12).fontColor(MUTED).width('100%')
    }.width('100%').padding(10).backgroundColor(PALE_BLUE).borderRadius(12)
  }

  private transferPercent(): number {
    return this.fraction >= 1 ? 100 : Math.min(99, Math.floor(100 *
      (this.transferTotal > 0 ? this.transferBytes / this.transferTotal : this.fraction)));
  }

  private transferMetrics(): string {
    const amount = this.transferTotal > 0 ?
      sizeLabel(this.transferBytes) + ' / ' + sizeLabel(this.transferTotal) + ' · ' + this.transferPercent() + '%' :
      this.transferBytes > 0 ? sizeLabel(this.transferBytes) : '';
    if (this.transferPaused) {
      return '已暂停 · 返回应用后继续' + (amount ? ' · ' + amount : '');
    }
    if (amount) {
      return amount + (this.transferSpeed > 0 && this.fraction < 1 ? ' · ' + sizeLabel(this.transferSpeed) + '/秒' : '');
    }
    return this.fraction >= 1 ? '100%' : '等待传输数据';
  }

  private transferHistory(failed: boolean): HistoryRow[] {
    return this.history.filter((row: HistoryRow): boolean => historyFailed(row.finished, row.detail) === failed);
  }

  private openTransfers(): void {
    if (this.tab !== 'transfers') {
      this.transferGroup = this.transferLabel || !this.history.length ? 'running' :
        this.transferHistory(true).length ? 'failed' : 'completed';
      this.tab = 'transfers';
    }
  }

  @Builder
  transferGroupButton(group: string, label: string, count: number) {
    Button(label + ' ' + count).type(ButtonType.Normal).layoutWeight(1).height(40).padding(0).borderRadius(9)
      .fontSize(13).fontColor(this.transferGroup === group ? BLUE : MUTED)
      .fontWeight(this.transferGroup === group ? FontWeight.Bold : FontWeight.Medium)
      .backgroundColor(this.transferGroup === group ? PALE_BLUE : WHITE)
      .accessibilityText(label + '，' + count + ' 项' + (this.transferGroup === group ? '，已选中' : ''))
      .onClick(() => { this.transferGroup = group; })
  }

  @Builder
  transfersScreen() {
    Column({ space: 14 }) {
      Row({ space: 3 }) {
        this.transferGroupButton('running', '运行中', this.uploadQueue.filter(
          (entry: UploadEntry): boolean => entry.state === '等待上传').length + (this.transferLabel ? 1 : 0))
        this.transferGroupButton('completed', '已完成', this.transferHistory(false).length)
        this.transferGroupButton('failed', '失败', this.transferHistory(true).length)
      }.width('100%').padding(4).backgroundColor(WHITE).borderRadius(12)
      if (this.transferGroup === 'running') {
        if (this.transferLabel) {
          this.transferStatus()
        } else {
          Text('暂无运行中的传输').fontSize(14).fontColor(MUTED).width('100%').margin({ top: 12 })
        }
      } else if (!this.transferHistory(this.transferGroup === 'failed').length) {
        Text(this.transferGroup === 'failed' ? '暂无失败记录' : '暂无已完成记录')
          .fontSize(14).fontColor(MUTED).width('100%').margin({ top: 12 })
      }
      List({ space: 8 }) {
        if (this.transferGroup === 'running') {
          ForEach(this.uploadQueue.filter((entry: UploadEntry): boolean => entry.state === '等待上传'),
            (entry: UploadEntry) => {
              ListItem() {
                Column({ space: 5 }) {
                  Text(entry.job.name).fontSize(15).fontColor(INK).width('100%')
                  Text(entry.state).fontSize(12).fontColor(MUTED).width('100%')
                }.padding(12).width('100%').borderRadius(13).backgroundColor(WHITE)
              }
            }, (entry: UploadEntry): string => String(entry.id))
        } else {
          ForEach(this.transferHistory(this.transferGroup === 'failed'), (item: HistoryRow) => {
            ListItem() {
              Column({ space: 6 }) {
                Text(item.label).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK).width('100%')
                Text(item.detail).fontSize(13).fontColor(this.transferGroup === 'failed' ? '#8E3725' : MUTED).width('100%')
                if (item.date || item.bytes !== undefined) {
                  Text((item.bytes === undefined ? '' : sizeLabel(item.bytes) + (item.date ? ' · ' : '')) + (item.date ?? ''))
                    .fontSize(12).fontColor(MUTED).width('100%')
                }
                if (item.download) {
                  Row({ space: 6 }) {
                    this.action('打开文件', () => { this.useDownloaded(item, false); })
                    this.action('另存为', () => { this.useDownloaded(item, true); }, !item.finished)
                  }.width('100%')
                }
                if (item.retry?.length || item.upload || item.offline) {
                  Button('重试').height(34).fontSize(13).backgroundColor(PALE_BLUE).fontColor(BLUE)
                    .enabled(!this.transferLabel).onClick(() => {
                      this.transferGroup = 'running';
                      if (item.upload) {
                        this.retryUpload(item);
                      } else if (item.offline) {
                        this.saveOffline(item.offline, item.id);
                      } else {
                        this.download(item.retry ?? [], item.id);
                      }
                    })
                }
              }.padding(13).width('100%').borderRadius(13).backgroundColor(WHITE)
            }
          }, (item: HistoryRow): string => String(item.id))
        }
      }.layoutWeight(1).width('100%')
    }.width('100%').layoutWeight(1).padding({ left: 20, right: 20, top: 10 })
  }

  @Builder
  settingsRow(name: string, detail: string, go: () => void) {
    Row({ space: 9 }) {
      Column({ space: 4 }) {
        Text(name).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK).width('100%')
        if (detail) {
          Text(detail).fontSize(12).fontColor(MUTED).width('100%').maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.layoutWeight(1)
      Text('›').fontSize(22).fontColor(MUTED)
    }.width('100%').constraintSize({ minHeight: 60 }).padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .borderRadius(11).border({ width: 1, color: LINE }).backgroundColor(WHITE).onClick(go)
  }

  @Builder
  sectionLabel(label: string) {
    Text(label).fontSize(12).fontWeight(FontWeight.Medium).fontColor(MUTED).width('100%')
      .padding({ left: 3, top: 11, bottom: 1 })
  }

  @Builder
  settingsScreen() {
    Scroll() {
      Column({ space: 8 }) {
        Row() {
          Text(this.settingsPage === 'server' ? '服务器设置' : this.settingsPage === 'account' ? '账号管理' :
            this.settingsPage === 'appearance' ? '显示与排序' : '设置')
            .fontSize(26).fontWeight(FontWeight.Bold).fontColor(INK).layoutWeight(1)
          this.action('返回', () => { this.backFromSettings(); })
        }.width('100%').margin({ bottom: 10 })
        if (this.settingsPage === 'home') {
          this.sectionLabel('账号与连接')
          this.settingsRow('服务器设置', this.serverOrigin || '尚未连接', () => { this.showServer(); })
          this.settingsRow('账号管理', this.username || '尚未登录', () => { this.settingsPage = 'account'; })
          this.sectionLabel('文件与传输')
          this.settingsRow('显示与排序', this.grid ? '网格视图' : '列表视图', () => { this.settingsPage = 'appearance'; })
          if (this.canAuthorizeDownloadFolder()) {
            this.settingsRow('下载位置', this.directDownloadFolder ? '保存到已授权目录' : '每次选择位置',
              () => { this.downloadDirectoryNote = ''; this.settingsPage = 'downloads'; })
          }
          this.settingsRow('传输记录', this.history.length + ' 条记录', () => {
            this.settingsPage = ''; this.openTransfers();
          })
          this.settingsRow('离线文件', this.offlineFiles.length + ' 个本地副本', () => {
            this.settingsPage = ''; this.tab = 'offline';
          })
          this.settingsRow('分享链接', '查看和撤销已创建的链接', () => {
            this.shareLinks = []; this.settingsPage = 'shares'; this.loadShareLinks();
          })
          this.sectionLabel('应用与版本')
          this.settingsRow('版本更新', this.pendingUpdate ? '已下载，等待签名' :
            this.updateBusy && this.updateNote ? '正在准备更新' : '当前版本 v' + this.installedVersion,
            () => { this.showUpdates(); })
        } else if (this.settingsPage === 'shares') {
          this.sharesSettings()
        } else if (this.settingsPage === 'downloads') {
          this.sectionLabel('下载保存位置')
          Text(this.directDownloadFolder ? new fileUri.FileUri(this.directDownloadFolder).name : '每次下载前选择位置')
            .fontSize(15).fontColor(INK).width('100%')
          Button(this.downloadDirectoryBusy ? '正在授权…' : '选择固定目录').height(42)
            .fontColor(WHITE).backgroundColor(BLUE).enabled(!this.downloadDirectoryBusy)
            .onClick(() => { this.configureDownloadFolder(); })
          if (this.directDownloadFolder) {
            this.action('每次选择位置', () => {
              this.setDownloadFolder('').catch(() => { this.downloadDirectoryNote = '无法保存设置，请重试。'; });
            })
          }
          if (this.downloadDirectoryNote) {
            Text(this.downloadDirectoryNote).fontSize(13).fontColor(MUTED).width('100%')
          }
        } else if (this.settingsPage === 'server') {
          this.sectionLabel('服务器地址')
          TextInput({ placeholder: '服务器地址', text: this.addressInput }).height(51).fontColor(INK)
            .backgroundColor(WHITE).borderRadius(11).border({ width: 1, color: LINE }).type(InputType.URL)
            .onChange((value: string) => { this.addressInput = value; this.settingsError = ''; })
          if (this.settingsError) {
            Text(this.settingsError).fontSize(13).fontColor('#9D402F').width('100%')
          }
          this.action('保存', () => { this.saveServer(); }, true)
        } else if (this.settingsPage === 'account') {
          this.sectionLabel('当前账号')
          Text(this.username || '尚未登录').fontSize(18).fontWeight(FontWeight.Medium).fontColor(INK)
            .width('100%').padding(14).borderRadius(11).backgroundColor(WHITE)
          if (this.ready) {
            Text('已启用记住登录。退出登录会清除本机凭据。').fontSize(13).fontColor(MUTED).width('100%')
            this.action('退出登录', () => { this.signOut(); })
          }
        } else {
          this.sectionLabel('默认文件视图')
          this.settingsRow('列表', this.grid ? '' : '当前视图', () => { this.grid = false; this.saveLibrary(); })
          this.settingsRow('网格', this.grid ? '当前视图' : '', () => { this.grid = true; this.saveLibrary(); })
          this.sectionLabel('排序')
          this.settingsRow('文件排序', this.sort, () => { this.title = '排序'; this.sheet = 'sort'; })
        }
      }.width('100%').constraintSize({ maxWidth: 560 }).padding({ left: 16, right: 16, top: 16, bottom: 24 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  footer() {
    Column({ space: 8 }) {
      if (this.transferLabel && this.tab !== 'transfers') {
        this.transferStatus()
      }
      if (this.status) {
        Row() {
          Text(this.status).fontSize(13).fontColor(INK).layoutWeight(1)
          Button('×').fontSize(18).fontColor(BLUE).backgroundColor(Color.Transparent).height(34)
            .accessibilityText('关闭提示').onClick(() => { this.status = ''; })
        }.width('100%').padding({ left: 12, right: 3 }).backgroundColor(PALE_BLUE).borderRadius(12)
      }
      if (this.tab === 'files' && this.selecting) {
        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(5) } }) {
          Text('已选 ' + this.selection.length + ' 项').fontSize(12).fontColor(MUTED)
            .height(44).margin({ right: 2 })
          if (this.selection.length) {
            this.action('下载', () => { this.download(this.chosen()); }, true)
            this.action('移动', () => { this.stage(this.chosen(), 'move'); })
            this.action('删除', () => { this.askDelete(this.chosen()); })
            this.action('更多', () => { this.title = '批量操作'; this.sheet = 'batch'; })
          }
          this.action('取消', () => { this.endSelection(); })
        }.width('100%')
      } else if (this.tab === 'files') {
        Row() {
          Text(this.visible().length + (this.library === 'search' && this.results.length >= 120 ? '+ 项' : ' 项'))
            .fontSize(12).fontColor(MUTED).layoutWeight(1)
          Text(sizeLabel(this.visible().reduce((size: number, item: FileItem): number =>
            size + (item.directory ? 0 : item.size), 0))).fontSize(12).fontColor(MUTED)
        }.width('100%').height(28)
      }
    }.padding({ left: 14, right: 14, top: 6, bottom: 9 }).width('100%')
      .border({ width: { top: 1 }, color: LINE })
  }

  @Builder
  fileActionRow(label: string, run: () => void, next: boolean = false, emphasis: boolean = false,
    destructive: boolean = false) {
    Button() {
      Row({ space: 10 }) {
        Text(label).fontSize(15).fontWeight(emphasis ? FontWeight.Medium : FontWeight.Regular)
          .fontColor(destructive ? '#B72D36' : emphasis ? BLUE : INK).layoutWeight(1)
        if (next) {
          Text('›').fontSize(22).fontColor(MUTED)
        }
      }.width('100%').height(48).padding({ left: 13, right: 13 })
    }.type(ButtonType.Normal).width('100%').height(48).padding(0).borderRadius(0)
      .backgroundColor(WHITE).accessibilityText(label).onClick(run)
  }

  @Builder
  fileActionDivider() {
    Row().width('100%').height(1).backgroundColor(LINE)
  }

  @Builder
  fileActionHeader(item: FileItem) {
    Row({ space: 10 }) {
      if (this.sheet !== 'details') {
        Button('‹').type(ButtonType.Normal).height(44).width(44).padding(0).borderRadius(11)
          .fontSize(25).fontColor(INK).backgroundColor(PAPER)
          .accessibilityText('返回文件操作').onClick(() => { this.sheet = 'details'; })
      } else {
        Stack() {
          Image(this.itemIcon(item)).width(24).height(24)
        }.width(40).height(40).borderRadius(11).backgroundColor(PAPER)
      }
      Column({ space: 4 }) {
        Text(this.sheet === 'details' ? item.name : '更多操作')
          .fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).width('100%')
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.sheet === 'details'
          ? (item.directory ? '文件夹' : sizeLabel(item.size)) + (item.modified ? '  ·  ' + item.modified.slice(0, 10) : '')
          : item.name).fontSize(12).fontColor(MUTED).width('100%')
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.layoutWeight(1)
      Button('×').type(ButtonType.Normal).height(44).width(44).padding(0).borderRadius(11)
        .fontSize(22).fontColor(MUTED).backgroundColor(PAPER).accessibilityText('关闭文件操作')
        .onClick(() => { this.closeSheet(); })
    }.width('100%')
  }

  @Builder
  fileActions(item: FileItem) {
    Column({ space: 12 }) {
      Row().width(32).height(4).borderRadius(2).backgroundColor('#CCD7E4')
      this.fileActionHeader(item)
      Scroll() {
        Column() {
          if (this.sheet === 'details') {
            if (this.previewFormat(item) && !item.directory) {
              this.fileActionRow('预览', () => { this.showPreview(item); })
              this.fileActionDivider()
            }
            this.fileActionRow(item.directory ? '下载文件夹' : '下载', () => { this.download([item]); }, false, true)
            this.fileActionDivider()
            if (!item.directory) {
              this.fileActionRow('分享', () => { this.active = item; this.title = '分享'; this.sheet = 'share-choice'; })
              this.fileActionDivider()
            } else {
              this.fileActionRow('分享链接', () => { this.startShare(item); })
              this.fileActionDivider()
            }
            this.fileActionRow('重命名', () => { this.showForm('rename', '重命名', item.name); })
            this.fileActionDivider()
            this.fileActionRow('更多', () => { this.sheet = 'file-more'; }, true)
          } else {
            if (item.directory) {
              this.fileActionRow(this.pinnedFolders.some((folder: FileItem): boolean => folder.path === item.path) ?
                '移除快捷目录' : '添加快捷目录', () => { this.togglePinnedFolder(item); })
              this.fileActionDivider()
            }
            this.fileActionRow(this.favorites.some((entry: FileItem) => entry.path === item.path) ? '取消收藏' : '收藏',
              () => { this.favorite(item); })
            this.fileActionDivider()
            this.fileActionRow('复制', () => { this.stage([item], 'copy'); })
            this.fileActionDivider()
            this.fileActionRow('移动', () => { this.stage([item], 'move'); })
            this.fileActionDivider()
            if (!item.directory && isArchive(item.name)) {
              this.fileActionRow('解压', () => {
                this.showForm('extract', '解压到同级目录', item.name.replace(/\.(zip|tar\.gz|tgz)$/i, '') + '-解压');
              })
            } else {
              this.fileActionRow('压缩', () => { this.showArchive([item]); })
            }
            this.fileActionDivider()
            if (!item.directory) {
              this.fileActionRow('保存离线', () => { this.saveOffline(item); })
              this.fileActionDivider()
              this.fileActionRow('用其他应用打开', () => { this.openWith(item); })
              this.fileActionDivider()
              this.fileActionRow('SHA-256 校验', () => { this.checkFileContent([item]); }, true)
              this.fileActionDivider()
            }
            if (this.library !== 'folder') {
              this.fileActionRow('所在目录', () => { this.closeSheet(); this.browse(parentPath(item.path)); })
              this.fileActionDivider()
            }
            this.fileActionRow('文件属性', () => { this.beginTool('properties', '文件属性'); }, true)
          }
        }.width('100%').border({ width: 1, color: LINE }).borderRadius(12).clip(true)
      }.width('100%').constraintSize({ maxHeight: 335 }).scrollBar(BarState.Auto)
      if (this.sheet === 'details') {
        this.fileActionRow('删除', () => { this.askDelete([item]); }, false, false, true)
      }
    }.width('100%').constraintSize({ maxWidth: 520 }).padding({ left: 16, right: 16, top: 10, bottom: 18 })
      .backgroundColor(WHITE).borderRadius({ topLeft: 22, topRight: 22 })
  }

  @Builder
  bottomNavigation() {
    Row({ space: 4 }) {
      BottomDestination({
        icon: $r('app.media.ui_folder'), label: '文件',
        active: this.tab === 'files' && (this.library === 'folder' || this.library === 'search'),
        onActivate: () => {
          if (this.tab !== 'files' || this.library !== 'folder') {
            this.tab = 'files'; this.useLibrary('folder');
          }
        }
      })
      BottomDestination({
        icon: $r('app.media.ui_favorite'), label: '收藏', active: this.tab === 'files' && this.library === 'favorites',
        onActivate: () => {
          if (this.library !== 'favorites') { this.useLibrary('favorites'); }
          this.tab = 'files';
        }
      })
      BottomDestination({
        icon: $r('app.media.ui_recent'), label: '最近', active: this.tab === 'files' && this.library === 'recent',
        onActivate: () => {
          if (this.library !== 'recent') { this.useLibrary('recent'); }
          this.tab = 'files';
        }
      })
      BottomDestination({
        icon: $r('app.media.ui_transfers'), label: '传输', active: this.tab === 'transfers',
        onActivate: () => { this.openTransfers(); }
      })
    }.width('100%').padding({ left: 8, right: 8, top: 4, bottom: 5 })
      .backgroundColor(WHITE).border({ width: { top: 1 }, color: LINE })
  }

  @Builder
  offlineScreen() {
    Column({ space: 10 }) {
      if (!this.offlineFiles.length) {
        Text('还没有离线文件').fontSize(16).fontColor(INK).margin({ top: 26 })
        Text('在文件操作中选择「保存离线」。').fontSize(13).fontColor(MUTED)
      } else {
        Text(this.offlineFiles.length + ' 个文件 · ' + sizeLabel(this.offlineFiles.reduce(
          (total: number, entry: OfflineEntry): number => total + entry.bytes, 0)))
          .fontSize(13).fontColor(MUTED).width('100%')
      }
      List({ space: 8 }) {
        ForEach(this.offlineFiles, (entry: OfflineEntry) => {
          ListItem() {
            Column({ space: 6 }) {
              Text(entry.file.name).fontSize(15).fontColor(INK).width('100%')
                .onClick(() => { this.openOffline(entry); })
              Text(sizeLabel(entry.bytes) + '  ·  ' + new Date(entry.savedAt).toLocaleDateString('zh-CN'))
                .fontSize(12).fontColor(MUTED).width('100%')
              Row({ space: 8 }) {
                this.action('打开', () => { this.openOffline(entry); }, true)
                this.action('分享', () => { this.openOffline(entry, true); })
                this.action('移除', () => {
                  this.offlineTarget = entry;
                  this.beginTool('remove-offline', '移除离线文件');
                })
              }.width('100%')
            }.width('100%').padding(12).backgroundColor(WHITE).borderRadius(13)
          }
        }, (entry: OfflineEntry): string => entry.id)
      }.width('100%').layoutWeight(1)
    }.width('100%').layoutWeight(1).padding({ left: 14, right: 14, top: 14 })
  }

  @Builder
  relocationPicker() {
    Row({ space: 8 }) {
      Text(this.relocationFolder === '/' ? '全部文件' : this.relocationFolder)
        .fontSize(14).fontColor(INK).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
      if (this.relocationFolder !== '/') {
        this.action('上一级', () => { this.openRelocationFolder(parentPath(this.relocationFolder)); })
      }
    }.width('100%').padding({ left: 10, right: 6 }).backgroundColor(PALE_BLUE).borderRadius(10)
    if (this.relocationLoading) {
      LoadingProgress().width(28).height(28).color(BLUE)
    } else if (this.relocationError) {
      Text(this.relocationError).fontSize(13).fontColor('#8E3725').width('100%')
      this.action('重新读取目录', () => { this.openRelocationFolder(this.relocationFolder); })
    }
    Scroll() {
      Column({ space: 6 }) {
        if (this.pinnedFolders.length) {
          this.sectionLabel('快捷目录')
          ForEach(this.pinnedFolders, (folder: FileItem) => {
            this.settingsRow(folder.name, folder.path, () => { this.openRelocationFolder(folder.path); })
          }, (folder: FileItem): string => folder.path)
        }
        if (this.recentDestinations.length) {
          this.sectionLabel('最近使用')
          ForEach(this.recentDestinations, (folder: string) => {
            this.settingsRow(folder === '/' ? '全部文件' : folder, '', () => { this.openRelocationFolder(folder); })
          }, (folder: string): string => folder)
        }
        if (this.relocationFolders.length) {
          this.sectionLabel('子文件夹')
          ForEach(this.relocationFolders, (folder: FileItem) => {
            this.settingsRow(folder.name, '', () => { this.openRelocationFolder(folder.path); })
          }, (folder: FileItem): string => folder.path)
        } else if (!this.relocationLoading && !this.relocationError) {
          Text('没有子文件夹').fontSize(13).fontColor(MUTED).width('100%').padding(8)
        }
      }.width('100%')
    }.width('100%').constraintSize({ maxHeight: 272 })
    if (invalidDestination(this.relocationFolder, this.relocating, this.relocationAction)) {
      Text('请选择其他目录。').fontSize(13).fontColor(MUTED).width('100%')
    }
    Button(this.toolBusy ? '处理中…' : (this.relocationAction === 'move' ? '移动' : '复制') +
      ' ' + this.relocating.length + ' 项到这里').height(44).width('100%').backgroundColor(BLUE).fontColor(WHITE)
      .enabled(!this.toolBusy && !this.relocationLoading && !this.relocationError &&
        !invalidDestination(this.relocationFolder, this.relocating, this.relocationAction))
      .onClick(() => { this.confirmRelocation(); })
  }

  @Builder
  relocationConflictPicker() {
    Text(this.relocationFolder).fontSize(13).fontColor(MUTED).width('100%')
    Scroll() {
      Column({ space: 7 }) {
        ForEach(this.relocationClashes, (item: FileItem) => {
          Text(item.name).fontSize(14).fontColor(INK).width('100%')
        }, (item: FileItem): string => item.path)
      }.padding(10).width('100%')
    }.width('100%').constraintSize({ maxHeight: 172 }).backgroundColor(WHITE).borderRadius(10)
    Text('替换仅用于同名文件。文件夹可以跳过或保留两份。').fontSize(13).fontColor(MUTED).width('100%')
    if (this.relocationError) {
      Text(this.relocationError).fontSize(13).fontColor('#8E3725').width('100%')
    }
    if (this.toolBusy) {
      Text('正在处理…').fontSize(14).fontColor(BLUE).width('100%')
    } else {
      Row({ space: 7 }) {
        this.action('跳过同名', () => { this.previewRelocation('skip'); })
        this.action('保留两份', () => { this.previewRelocation('keep'); }, true)
        this.action('替换文件', () => { this.previewRelocation('replace'); })
      }.width('100%')
      this.action('返回选目录', () => { this.backToDestination(); })
    }
  }

  @Builder
  relocationPreview() {
    Text(this.relocationFolder).fontSize(13).fontColor(MUTED).width('100%')
    Scroll() {
      Column({ space: 8 }) {
        ForEach(this.relocationPlan, (step: RelocationStep) => {
          Column({ space: 3 }) {
            Text(step.item.path).fontSize(13).fontColor(INK).width('100%')
            Text(step.action === 'skip' ? '跳过同名项' : step.action === 'blocked' ? step.reason :
              (step.action === 'replace' ? '替换 ' : step.action === 'rename' ? '保留为 ' : '移至 ') + step.destination)
              .fontSize(12).fontColor(step.action === 'replace' || step.action === 'blocked' ? '#8E3725' : BLUE)
              .width('100%')
          }.width('100%').padding(8).borderRadius(8).backgroundColor(WHITE)
        }, (step: RelocationStep): string => step.item.path)
      }.width('100%')
    }.width('100%').constraintSize({ maxHeight: 280 })
    if (this.relocationError) {
      Text(this.relocationError).fontSize(13).fontColor('#8E3725').width('100%')
    }
    Button(this.toolBusy ? '处理中…' : '确认执行').height(44).width('100%')
      .backgroundColor(BLUE).fontColor(WHITE).enabled(!this.toolBusy).onClick(() => { this.applyRelocation(); })
    if (!this.toolBusy) {
      this.action('返回', () => { this.relocationClashes.length ? this.sheet = 'relocation-conflicts' : this.backToDestination(); })
    }
  }

  @Builder
  relocationResult() {
    Text(this.relocationSummary).fontSize(14).fontColor(INK).width('100%')
    if (this.relocationFailures.length) {
      Scroll() {
        Column({ space: 9 }) {
          ForEach(this.relocationFailures, (failure: RelocationFailure) => {
            Text(failure.item.name).fontSize(14).fontColor(INK).width('100%')
            Text(failure.reason).fontSize(12).fontColor('#8E3725').width('100%')
          }, (failure: RelocationFailure): string => failure.item.path)
        }.width('100%').padding(10)
      }.width('100%').constraintSize({ maxHeight: 215 }).backgroundColor(WHITE).borderRadius(10)
      this.action('重试失败项', () => {
        this.relocating = this.relocationFailures.map((failure: RelocationFailure): FileItem => failure.item);
        this.backToDestination();
        this.openRelocationFolder(this.relocationFolder);
      }, true)
    }
  }

  @Builder
  modalSurface() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column().width('100%').height('100%').backgroundColor('#66132943').onClick(() => { this.closeSheet(); })
      Column({ space: 12 }) {
        if (this.active && this.isFileActionSheet()) {
          this.fileActions(this.active)
        } else {
          Row({ space: 8 }) {
            Text(this.title).fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
            this.action('关闭', () => { this.closeSheet(); })
          }.width('100%')
        }
        if (this.sheet === 'search-scope') {
          TextInput({ text: this.searchScopeInput, placeholder: '/目录/' }).height(42).fontColor(INK)
            .backgroundColor(WHITE).onChange((value: string) => { this.searchScopeInput = value; })
          Row({ space: 8 }) {
            this.action('应用目录', () => {
              const folder = this.searchScopeInput.trim().replace(/^\/+|\/+$/g, '');
              this.searchScope = folder ? '/' + folder + '/' : '';
              this.endSelection(); this.closeSheet(); this.searchEverywhere(this.searched);
            }, true)
            this.action('全部目录', () => {
              this.searchScope = ''; this.endSelection(); this.closeSheet(); this.searchEverywhere(this.searched);
            })
          }.width('100%')
        } else if (this.sheet === 'share-choice' && this.active) {
          this.action('创建分享链接', () => { if (this.active) { this.startShare(this.active); } }, true)
          this.action('通过系统分享文件', () => { if (this.active) { this.openWith(this.active, true); } })
        } else if (this.sheet === 'share-create') {
          Text(this.active?.name ?? '').fontSize(15).fontColor(INK).width('100%')
          if (this.createdShare) {
            Text(this.service.shareUrl(this.createdShare)).fontSize(13).fontColor(BLUE).width('100%')
              .copyOption(CopyOptions.LocalDevice)
            Text(this.shareExpiry(this.createdShare)).fontSize(12).fontColor(MUTED).width('100%')
            this.action('复制链接', () => {
              if (this.createdShare) { this.copyValue(this.service.shareUrl(this.createdShare), '已复制分享链接'); }
            }, true)
          } else {
            this.sectionLabel('有效期')
            Row({ space: 7 }) {
              ForEach([1, 7, 30], (days: number) => {
                this.action(days + ' 天', () => { if (!this.toolBusy) { this.shareDays = days; } }, this.shareDays === days)
              })
            }.width('100%')
            Text('持有链接的人可访问此文件或文件夹。').fontSize(13).fontColor(MUTED).width('100%')
            Button(this.toolBusy ? '正在创建…' : '创建链接').height(44).width('100%').backgroundColor(BLUE)
              .fontColor(WHITE).enabled(!this.toolBusy).onClick(() => { this.createLink(); })
          }
          if (this.shareNote) {
            Text(this.shareNote).fontSize(13).fontColor('#8E3725').width('100%')
          }
        } else if (this.sheet === 'share-revoke') {
          Text('撤销后，这条链接将无法访问。').fontSize(14).fontColor(MUTED).width('100%')
          if (this.shareNote) {
            Text(this.shareNote).fontSize(13).fontColor('#8E3725').width('100%')
          }
          Button(this.toolBusy ? '正在撤销…' : '确认撤销').height(44).width('100%').backgroundColor('#8E3725')
            .fontColor(WHITE).enabled(!this.toolBusy).onClick(() => { this.revokeLink(); })
        } else if (this.sheet === 'recent-searches') {
          Scroll() {
            Column({ space: 6 }) {
              ForEach(this.recentSearches, (term: string) => {
                this.settingsRow(term, '', () => { this.closeSheet(); this.searchEverywhere(term); })
              }, (term: string): string => term)
            }.width('100%')
          }.width('100%').constraintSize({ maxHeight: 300 })
          this.action('清空搜索记录', () => { this.recentSearches = []; this.saveLibrary(); this.closeSheet(); })
        } else if (this.sheet === 'relocation') {
          this.relocationPicker()
        } else if (this.sheet === 'relocation-conflicts') {
          this.relocationConflictPicker()
        } else if (this.sheet === 'relocation-preview') {
          this.relocationPreview()
        } else if (this.sheet === 'relocation-result') {
          this.relocationResult()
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
                this.kind = kind; this.endSelection();
              }, this.kind === kind)
            })
          }.width('100%')
          this.sectionLabel('修改时间')
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(7), cross: LengthMetrics.vp(5) } }) {
            ForEach([0, 7, 30], (days: number) => {
              this.action(days ? '近 ' + days + ' 天' : '不限', () => {
                this.modifiedDays = days; this.endSelection();
              }, days === this.modifiedDays)
            })
          }.width('100%')
          this.sectionLabel('文件大小')
          Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(7), cross: LengthMetrics.vp(5) } }) {
            ForEach([0, 1048576, 10485760, 104857600], (bytes: number) => {
              this.action(bytes ? '≥ ' + sizeLabel(bytes) : '不限', () => {
                this.minimumBytes = bytes; this.endSelection();
              }, bytes === this.minimumBytes)
            })
          }.width('100%')
          this.action('完成', () => { this.closeSheet(); }, true)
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
            if (this.canBatchRename()) { this.action('批量重命名', () => { this.openBatchRename(); }) }
            if (this.canCompare()) { this.action('比对内容', () => { this.checkFileContent(this.chosen()); }) }
          }.width('100%')
        } else if (this.sheet === 'new' || this.sheet === 'new-file' || this.sheet === 'rename' || this.sheet === 'archive' ||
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
          Text('以下项目将从服务器永久删除。文件夹内的内容也会一并删除。')
            .fontSize(14).fontColor(MUTED).width('100%')
          Scroll() {
            Column({ space: 10 }) {
              ForEach(this.pendingDelete, (item: FileItem) => {
                Column({ space: 2 }) {
                  Text(item.name).fontSize(14).fontColor(INK).width('100%')
                  if (this.library === 'search' || this.library === 'favorites' || this.library === 'recent') {
                    Text(parentPath(item.path)).fontSize(12).fontColor(MUTED).width('100%')
                  }
                }.width('100%')
              }, (item: FileItem): string => item.path)
            }.width('100%').padding(10)
          }.width('100%').constraintSize({ maxHeight: 200 }).backgroundColor(WHITE).borderRadius(10)
          Button('永久删除').backgroundColor('#8E3725').fontColor(WHITE).height(44)
            .onClick(() => { this.remove(); })
        } else if (this.sheet === 'upload-conflict') {
          Text(this.conflictName).fontSize(15).fontColor(INK).width('100%')
            .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.uploadQueue.length > 1) {
            Row({ space: 10 }) {
              Toggle({ type: ToggleType.Switch, isOn: this.conflictAll })
                .onChange((value: boolean) => { this.conflictAll = value; })
              Text('应用到本批次其他同名文件').fontSize(13).fontColor(MUTED).layoutWeight(1)
            }.width('100%')
          }
          Row({ space: 8 }) {
            this.action('跳过', () => { this.resolveConflict('skip'); })
            this.action('保留两份', () => { this.resolveConflict('keep'); }, true)
            this.action('覆盖', () => { this.resolveConflict('replace'); })
          }.width('100%')
        } else if (this.sheet === 'directory-tools') {
          if (this.library === 'folder') {
            this.settingsRow('当前目录统计', '数量、大小和文件类型', () => { this.showStatistics(); })
            this.settingsRow('粘贴文字创建文件', '', () => { this.createClipboardText(); })
          }
          this.settingsRow('导出 CSV 清单', '导出当前列表的筛选结果', () => { this.exportCsv(); })
        } else if (this.sheet === 'properties' && this.active) {
          Text(this.active.name).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK)
            .width('100%').copyOption(CopyOptions.LocalDevice)
          Text(this.active.directory ? '类型  文件夹' :
            '类型  ' + (this.active.mime || '文件') + '\n大小  ' + sizeLabel(this.active.size) + '（' + this.active.size + ' 字节）')
            .fontSize(13).fontColor(MUTED).width('100%')
          Text('修改时间  ' + (this.active.modified || '未知')).fontSize(13).fontColor(MUTED).width('100%')
          Text(this.active.path).fontSize(13).fontColor(INK).width('100%').copyOption(CopyOptions.LocalDevice)
          Row({ space: 8 }) {
            this.action('复制文件名', () => { if (this.active) { this.copyName(this.active); } })
            this.action('复制路径', () => { if (this.active) { this.copyValue(this.active.path, '已复制路径。'); } })
          }.width('100%')
        } else if (this.sheet === 'checksum') {
          if (this.toolBusy) {
            Text('正在计算校验值…').fontSize(13).fontColor(MUTED).width('100%')
          }
          if (this.compareItems.length) {
            Text(this.compareItems[0].name).fontSize(14).fontColor(INK).width('100%')
            if (this.hashA) {
              Text(this.hashA).fontSize(12).fontColor(MUTED).width('100%')
                .wordBreak(WordBreak.BREAK_ALL).copyOption(CopyOptions.LocalDevice)
            }
          }
          if (this.compareItems.length === 2) {
            Text(this.compareItems[1].name).fontSize(14).fontColor(INK).width('100%')
            if (this.hashB) {
              Text(this.hashB).fontSize(12).fontColor(MUTED).width('100%')
                .wordBreak(WordBreak.BREAK_ALL).copyOption(CopyOptions.LocalDevice)
            }
          }
          if (this.hashA && this.compareItems.length === 1) {
            this.action('复制校验值', () => { this.copyValue(this.hashA, '已复制校验值。'); })
          }
        } else if (this.sheet === 'batch-rename') {
          TextInput({ placeholder: this.numberRenames ? '新文件的统一前缀' : '在原文件名前添加的前缀',
            text: this.renamePrefix }).height(48).backgroundColor(WHITE).fontColor(INK).enabled(!this.toolBusy)
            .onChange((value: string) => { this.renamePrefix = value; this.renamePreview = []; })
          Row({ space: 9 }) {
            this.action('添加前缀', () => { this.numberRenames = false; this.renamePreview = []; }, !this.numberRenames)
            this.action('按序编号', () => { this.numberRenames = true; this.renamePreview = []; }, this.numberRenames)
          }.width('100%')
          if (this.renamePreview.length) {
            Scroll() {
              Column({ space: 8 }) {
                ForEach(this.renamePreview, (move: RenameTarget) => {
                  Text(move.item.name + ' → ' + move.name).width('100%').fontSize(12).fontColor(INK)
                }, (move: RenameTarget) => move.item.path)
              }.width('100%')
            }.width('100%').constraintSize({ maxHeight: 180 })
          }
          Row({ space: 8 }) {
            this.action('预览名称', () => { if (!this.toolBusy) { this.planRenames(); } })
            if (this.renamePreview.length) {
              this.action(this.toolBusy ? '处理中…' : '确认重命名', () => { this.applyRenames(); }, true)
            }
          }.width('100%')
        } else if (this.sheet === 'statistics' && this.directorySummary) {
          Text('文件 ' + this.directorySummary.files + ' 个 · 文件夹 ' + this.directorySummary.folders + ' 个')
            .fontSize(15).fontColor(INK).width('100%')
          Text('文件总大小  ' + sizeLabel(this.directorySummary.bytes)).fontSize(15).fontColor(INK).width('100%')
          Text('仅统计这一层目录。').fontSize(12).fontColor(MUTED).width('100%')
          ForEach(this.directorySummary.types, (entry: TypeCount) => {
            Row() {
              Text(entry.label).fontSize(13).fontColor(INK).layoutWeight(1)
              Text(entry.count + ' 个').fontSize(13).fontColor(MUTED)
            }.width('100%')
          }, (entry: TypeCount) => entry.label)
        } else if (this.sheet === 'paste-file') {
          TextInput({ placeholder: '文件名', text: this.field }).height(47).backgroundColor(WHITE).fontColor(INK)
            .onChange((value: string) => { this.field = value; })
          TextArea({ placeholder: '粘贴或输入要保存的文字', text: this.pastedText }).height(148)
            .backgroundColor(WHITE).fontColor(INK).maxLength(500000)
            .onChange((value: string) => { this.pastedText = value; })
          Row({ space: 9 }) {
            PasteButton({ text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
              .height(44).onClick((event: ClickEvent, result: PasteButtonOnClickResult) => {
                if (result === PasteButtonOnClickResult.SUCCESS && !this.toolBusy) { this.pasteIntoFile(); }
              })
            this.action(this.toolBusy ? '正在保存…' : '保存文本文件', () => { this.savePastedText(); }, true)
          }.width('100%')
        } else if (this.sheet === 'remove-offline') {
          Text('移除手机里的副本“' + (this.offlineTarget?.file.name ?? '') + '”？')
            .fontSize(14).fontColor(INK).width('100%')
          this.action('移除本地副本', () => { this.removeOffline(); }, true)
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
            if (this.updatePercent >= 0) {
              Column({ space: 8 }) {
                Row({ space: 8 }) {
                  Text(this.updateNote).fontSize(14).fontColor(INK).layoutWeight(1)
                  Text(this.updatePercent + '%').fontSize(14).fontWeight(FontWeight.Medium).fontColor(BLUE)
                }.width('100%')
                Progress({ value: this.updatePercent, total: 100, type: ProgressType.Linear })
                  .color(BLUE).backgroundColor(LINE).width('100%')
              }.width('100%')
            } else {
              Row({ space: 9 }) {
                LoadingProgress().width(25).height(25).color(BLUE)
                Text('正在检查更新…').fontSize(14).fontColor(MUTED)
              }.width('100%')
            }
          } else {
            this.action('检查更新', () => { this.checkUpdate(); }, true)
          }
          if (this.updateNote && !this.updateBusy) {
            Text(this.updateNote).fontSize(13).fontColor(MUTED).width('100%')
          }
          if (this.latestNotes) {
            Text('v' + this.latestVersion + ' 更新内容').fontSize(14).fontWeight(FontWeight.Bold)
              .fontColor(INK).width('100%')
            Scroll() {
              Text(this.latestNotes).fontSize(14).fontColor(INK).lineHeight(22).width('100%')
            }.width('100%').constraintSize({ maxHeight: 205 }).align(Alignment.TopStart)
          }
        } else if (this.sheet === 'preview') {
          if (this.previewPdf) {
            PdfView({ controller: this.pdfController }).width('100%').height('55%')
          } else if (this.previewUri) {
            Image(this.previewUri).objectFit(ImageFit.Contain).width('100%').height(330)
              .gesture(SwipeGesture({ direction: SwipeDirection.Horizontal }).onAction((event: GestureEvent) => {
                this.stepImagePreview(event.angle < -90 || event.angle > 90 ? 1 : -1);
              }))
            Row({ space: 8 }) {
              if (this.imagePreviewNeighbor(-1)) {
                this.action('上一张', () => { this.stepImagePreview(-1); })
              }
              if (this.imagePreviewNeighbor(1)) {
                this.action('下一张', () => { this.stepImagePreview(1); })
              }
            }.width('100%')
          } else if (this.previewTextReady) {
            this.textPreview()
          } else {
            Scroll() {
              Text(this.preview).fontSize(13).fontFamily('monospace').fontColor(INK)
                .width('100%').copyOption(CopyOptions.LocalDevice)
            }.width('100%').constraintSize({ maxHeight: 330 }).align(Alignment.TopStart)
          }
          if (this.active) {
            Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(7), cross: LengthMetrics.vp(7) } }) {
              this.action('下载', () => { if (this.active) { this.download([this.active]); } }, true)
              this.action('用其他应用打开', () => { if (this.active) { this.openWith(this.active); } })
              this.action('更多', () => {
                const item = this.active;
                if (item && !this.transfer) { this.closeSheet(); this.showDetails(item); }
              })
              if (this.previewTextReady) {
                this.action('编辑文本', () => { if (this.active) { this.beginEdit(this.active); } })
              }
            }.width('100%')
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
        if (this.toolNote && ['properties', 'checksum', 'batch-rename', 'paste-file', 'remove-offline'].includes(this.sheet)) {
          Text(this.toolNote).fontSize(13).fontColor(MUTED).width('100%')
        }
      }.width('100%').constraintSize({ maxWidth: 520 })
        .padding({
          left: this.isFileActionSheet() ? 0 : 18, right: this.isFileActionSheet() ? 0 : 18,
          top: this.isFileActionSheet() ? 0 : 17, bottom: this.isFileActionSheet() ? 0 : 24
        }).backgroundColor(this.isFileActionSheet() ? WHITE : PAPER).borderRadius({ topLeft: 24, topRight: 24 })
    }.width('100%').height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.settingsPage) {
        this.settingsScreen()
      } else if (this.ready) {
        Column() {
          this.heading()
          if (this.tab === 'files') {
            Column() { this.fileScreen() }.layoutWeight(1).width('100%')
              .padding({ left: 9, right: 9, top: 9 })
          } else if (this.tab === 'offline') {
            this.offlineScreen()
          } else {
            this.transfersScreen()
          }
          this.footer()
          if (!this.selecting || this.tab !== 'files') {
            this.bottomNavigation()
          }
        }.width('100%').constraintSize({ maxWidth: 680 }).height('100%')
      } else {
        this.loginScreen()
      }
      if (this.sheet) {
        this.modalSurface()
      }
    }.width('100%').height('100%').backgroundColor(PAPER)
  }
}
