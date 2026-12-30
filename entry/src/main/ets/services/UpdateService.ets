import { bundleManager, common, Want, wantConstant } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { preferences } from '@kit.ArkData';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { rcp } from '@kit.RemoteCommunicationKit';

const REPOSITORY = 'yhxi/FileBrowser-HarmonyOS';
const RELEASE_API = 'https://api.github.com/repos/' + REPOSITORY + '/releases/latest';
const RELEASE_FILES = 'https://github.com/' + REPOSITORY + '/releases/download/';
const PENDING = 'pending-update';
const MAX_BYTES = 64 * 1024 * 1024;
const VERSION = /^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$/;

interface GitHubAsset {
  name: string;
  state: string;
  size: number;
  digest?: string;
  browser_download_url: string;
}

interface GitHubRelease {
  tag_name: string;
  draft: boolean;
  prerelease: boolean;
  assets: GitHubAsset[];
  body?: string | null;
}

export interface UpdatePackage {
  version: string;
  bytes: number;
  sha256: string;
  notes?: string;
}

export interface LatestRelease {
  version: string;
  notes: string;
  update?: UpdatePackage;
}

export function releaseNotes(value: string | null | undefined): string {
  return (value ?? '').slice(0, 5000)
    .replace(/\r\n/g, '\n')
    .replace(/^\s{0,3}#{1,6}[ \t]+/gm, '')
    .replace(/^\s{0,3}[-*][ \t]+/gm, '• ')
    .replace(/\[([^\]\n]+)\]\([^\n)]+\)/g, '$1')
    .replace(/\*\*|\x60/g, '')
    .trim();
}

export function isNewerVersion(candidate: string, installed: string): boolean {
  if (!VERSION.test(candidate) || !VERSION.test(installed)) {
    return false;
  }
  const left = candidate.split('.');
  const right = installed.split('.');
  for (let i = 0; i < left.length; i++) {
    const delta = Number(left[i]) - Number(right[i]);
    if (delta !== 0) {
      return delta > 0;
    }
  }
  return false;
}

function packageName(version: string): string {
  return 'FileBrowser-HarmonyOS-' + version + '-unsigned.hap';
}

function packageUrl(version: string): string {
  return RELEASE_FILES + 'v' + version + '/' + packageName(version);
}

function validPackage(update: UpdatePackage): boolean {
  return typeof update.version === 'string' && VERSION.test(update.version) &&
    Number.isInteger(update.bytes) && update.bytes > 0 && update.bytes <= MAX_BYTES &&
    typeof update.sha256 === 'string' && /^[0-9a-f]{64}$/.test(update.sha256);
}

async function matchesFile(path: string, update: UpdatePackage): Promise<boolean> {
  const stat = await fs.stat(path);
  if (!stat.isFile() || stat.size !== update.bytes) {
    return false;
  }
  const file = await fs.open(path, fs.OpenMode.READ_ONLY);
  try {
    const digest = cryptoFramework.createMd('SHA256');
    const buffer = new ArrayBuffer(128 * 1024);
    let bytes = 0;
    while (bytes < update.bytes) {
      const read = await fs.read(file.fd, buffer);
      if (read <= 0) {
        return false;
      }
      bytes += read;
      await digest.update({ data: new Uint8Array(buffer, 0, read) });
    }
    const result = await digest.digest();
    let hex = '';
    for (let i = 0; i < result.data.length; i++) {
      hex += result.data[i].toString(16).padStart(2, '0');
    }
    return bytes === update.bytes && hex === update.sha256;
  } finally {
    await fs.close(file);
  }
}

export class UpdateService {
  readonly installedVersion: string;
  private context: common.UIAbilityContext;
  private store: preferences.Preferences;

  constructor(context: common.UIAbilityContext, store: preferences.Preferences) {
    this.context = context;
    this.store = store;
    this.installedVersion = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
  }

  private path(update: UpdatePackage): string {
    return this.context.filesDir + '/' + packageName(update.version);
  }

  async restore(): Promise<UpdatePackage | undefined> {
    await fs.unlink(this.context.filesDir + '/update-download.part').catch(() => {});
    const saved = this.store.getSync(PENDING, '') as string;
    if (!saved) {
      return undefined;
    }
    let update: UpdatePackage | undefined;
    try {
      update = JSON.parse(saved) as UpdatePackage;
      if (validPackage(update) && isNewerVersion(update.version, this.installedVersion) &&
        await matchesFile(this.path(update), update)) {
        return update;
      }
    } catch {
      // A damaged or missing package must be downloaded again.
    }
    if (update && typeof update.version === 'string' && VERSION.test(update.version)) {
      await fs.unlink(this.path(update)).catch(() => {});
    }
    this.store.deleteSync(PENDING);
    await this.store.flush();
    return undefined;
  }

  async check(): Promise<LatestRelease | undefined> {
    const handle = http.createHttp();
    try {
      const reply = await handle.request(RELEASE_API, {
        header: { 'Accept': 'application/vnd.github+json', 'User-Agent': 'FileBrowser-HarmonyOS' },
        expectDataType: http.HttpDataType.STRING, usingCache: false, connectTimeout: 8000, readTimeout: 12000
      });
      if (reply.responseCode !== 200) {
        throw new Error('GitHub 检查失败（HTTP ' + reply.responseCode + '）。');
      }
      const release = JSON.parse(reply.result as string) as GitHubRelease;
      if (!release.tag_name.startsWith('v') || release.draft || release.prerelease) {
        return undefined;
      }
      const version = release.tag_name.slice(1);
      if (!VERSION.test(version)) {
        return undefined;
      }
      const notes = releaseNotes(release.body);
      if (!isNewerVersion(version, this.installedVersion)) {
        return { version: version, notes: notes };
      }
      const asset = release.assets.find((value: GitHubAsset): boolean =>
        value.name === packageName(version) && value.state === 'uploaded' &&
        value.browser_download_url === packageUrl(version));
      if (!asset || !asset.digest?.startsWith('sha256:')) {
        throw new Error('GitHub 发布页缺少更新包或校验值。');
      }
      const update: UpdatePackage = { version: version, bytes: asset.size, sha256: asset.digest.slice(7), notes: notes };
      if (!validPackage(update)) {
        throw new Error('更新包信息不完整。');
      }
      return { version: version, notes: notes, update: update };
    } finally {
      handle.destroy();
    }
  }

  async download(update: UpdatePackage, progress: (received: number) => void, verifying: () => void): Promise<void> {
    const temporary = this.context.filesDir + '/update-download.part';
    const target = this.path(update);
    const session = rcp.createSession({
      requestConfiguration: {
        tracing: {
          httpEventsHandler: {
            onDownloadProgress: (_total: number, received: number): void => { progress(received); }
          }
        }
      }
    });
    try {
      const destination: rcp.DownloadToFile = { kind: 'file', file: temporary };
      const response = await session.downloadToFile(packageUrl(update.version), destination);
      if (response.statusCode !== 200) {
        throw new Error('更新下载失败（HTTP ' + response.statusCode + '）。');
      }
      verifying();
      if (!await matchesFile(temporary, update)) {
        throw new Error('更新包校验失败，请重新下载。');
      }
      await fs.rename(temporary, target);
      this.store.putSync(PENDING, JSON.stringify(update));
      await this.store.flush();
    } finally {
      session.close();
      await fs.unlink(temporary).catch(() => {});
    }
  }

  async open(update: UpdatePackage): Promise<void> {
    const want: Want = {
      action: 'ohos.want.action.viewData',
      type: 'openharmony.hap',
      uri: fileUri.getUriFromPath(this.path(update)),
      flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
      parameters: { 'ohos.ability.params.showDefaultPicker': true }
    };
    await this.context.startAbility(want);
  }

  async exportPackage(update: UpdatePackage): Promise<boolean> {
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [packageName(update.version)];
    const targets = await new picker.DocumentViewPicker(this.context).save(options);
    if (!targets.length) {
      return false;
    }
    const output = await fs.open(targets[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      await fs.copyFile(this.path(update), output.fd);
    } finally {
      await fs.close(output);
    }
    return true;
  }
}
