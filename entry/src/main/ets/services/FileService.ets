import { http } from '@kit.NetworkKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { util } from '@kit.ArkTS';

export const DEFAULT_SOURCE = 'folder';
const SESSION_COOKIE = 'filebrowser_quantum_jwt';

interface RawItem {
  name: string;
  type?: string;
  size?: number;
  modified?: string;
}

interface Listing {
  files?: RawItem[];
  folders?: RawItem[];
  content?: string;
  checksums?: Record<string, string>;
}

interface SearchHit extends RawItem {
  path: string;
  source: string;
}

interface ArchiveRequest {
  fromSource: string;
  destination: string;
  paths?: string[];
  path?: string;
  format?: string;
}

export interface FileItem {
  name: string;
  path: string;
  directory: boolean;
  size: number;
  modified: string;
  mime: string;
}

export interface ShareLink {
  hash: string;
  path?: string;
  source?: string;
  shareURL?: string;
  expire?: number;
  canEditShare?: boolean;
}

interface ShareRequest {
  path: string;
  source: string;
  expires: string;
  unit: string;
  allowCreate: boolean;
  allowModify: boolean;
  allowDelete: boolean;
  allowReplacements: boolean;
}

interface MoveItem {
  fromSource: string;
  toSource: string;
  fromPath: string;
  toPath: string;
  message?: string;
}

interface MoveRequest {
  items: MoveItem[];
  action: string;
  overwrite: boolean;
  rename: boolean;
}

interface OperationResult {
  failed?: MoveItem[];
}

function moveFailure(message: string): string {
  if (/access denied|permission|read.only/i.test(message)) {
    return '没有权限执行操作。';
  }
  if (/does not exist|no such file|not found/i.test(message)) {
    return '源文件或目标目录已不存在。';
  }
  if (/quota|no space|storage/i.test(message)) {
    return '目标空间不足或已达到配额。';
  }
  if (/exist|not empty/i.test(message)) {
    return '目标已存在同名项目。';
  }
  return '服务器未能完成该项目。';
}

export class ApiError extends Error {
  status: number;
  constructor(status: number) {
    super(ApiError.describe(status));
    this.status = status;
  }

  private static describe(status: number): string {
    switch (status) {
      case 401: return '请登录，或检查用户名、密码和验证码。';
      case 403: return '服务器拒绝了此操作，请检查账号权限或登录状态。';
      case 404: return '找不到这个文件或目录，请刷新后重试。';
      case 409: return '目标位置已有同名文件或文件夹。';
      case 413: return '文件超过服务器允许的上传大小。';
      case 507: return '服务器存储空间不足。';
      default: return '请求失败（HTTP ' + status + '）。';
    }
  }
}

export function temporaryFileError(error: Error): boolean {
  if (error instanceof ApiError) {
    return temporaryServerStatus(error.status);
  }
  return /network|connect|resolve|timeout|timed out|receive|网络|连接|超时/i.test(error.message) ||
    [2300005, 2300006, 2300007, 2300028, 2300055, 2300056].includes((error as TransferNetworkError).code);
}

function temporaryServerStatus(status: number): boolean {
  return [500, 502, 503, 504].includes(status);
}

interface TransferNetworkError extends Error {
  code: number;
}

export function describeFileError(error: Error, authenticated: boolean): string {
  if (error instanceof ApiError) {
    if (error.status === 401 && authenticated) {
      return '登录会话已过期，请重新登录后再试。';
    }
    if (temporaryServerStatus(error.status)) {
      return '文件服务器暂时不可用，请稍后重试。';
    }
  } else if (temporaryFileError(error)) {
    const code = (error as TransferNetworkError).code;
    if (code === 2300006 || /resolve/i.test(error.message)) {
      return '无法解析服务器地址，请检查网络和服务器地址。';
    }
    if (code === 2300028 || /timeout|timed out/i.test(error.message)) {
      return '连接文件服务器超时，请检查网络后重试。';
    }
    return '无法连接文件服务器，请检查网络后重试。';
  }
  return error.message || '文件操作失败，请重试。';
}

export function childPath(parent: string, name: string, directory: boolean = false): string {
  return parent.replace(/\/+$/, '') + '/' + name + (directory ? '/' : '');
}

export function parentPath(path: string): string {
  const item = path.replace(/\/+$/, '');
  return item.slice(0, item.lastIndexOf('/') + 1) || '/';
}

function query(values: Record<string, string>): string {
  return Object.keys(values).map((key: string): string =>
    encodeURIComponent(key) + '=' + encodeURIComponent(values[key])).join('&');
}

function checkStatus(status: number): void {
  if (status < 200 || status >= 300) {
    throw new ApiError(status);
  }
}

export function readSessionCookie(cookies: string | string[] | undefined, header: Object,
  https: boolean): string {
  // Network Kit exposes libcurl's tab-separated cookie records in HttpResponse.cookies.
  const stored = Array.isArray(cookies) ? cookies.slice() : [cookies ?? ''];
  for (const entry of stored) {
    for (const line of entry.split(/\r?\n/)) {
      const fields = line.split('\t');
      if (fields.length === 7 && fields[5] === SESSION_COOKIE && /^[A-Za-z0-9._~-]+$/.test(fields[6]) &&
        (https || fields[3] === 'FALSE')) {
        return SESSION_COOKIE + '=' + fields[6];
      }
    }
  }

  const headers = header as Record<string, string | string[]>;
  for (const name of Object.keys(headers)) {
    if (name.toLowerCase() === 'set-cookie') {
      const value = headers[name];
      stored.push(...(Array.isArray(value) ? value : [value]));
    }
  }
  for (const value of stored) {
    if (typeof value !== 'string') {
      continue;
    }
    for (const line of value.split(/\r?\n|,(?=\s*[^\s;,=]+=)/)) {
      const match = /^\s*(filebrowser_quantum_jwt=[A-Za-z0-9._~-]+)(?=\s*(?:;|$))/.exec(line);
      if (match && (https || !/;\s*Secure\s*(?=;|$)/i.test(line))) {
        return match[1];
      }
    }
  }
  return '';
}

export class FileService {
  private server: string = '';
  private source: string = DEFAULT_SOURCE;
  private cookie: string = '';
  private authenticatedAt: number = 0;

  configure(server: string, source: string): void {
    this.server = server;
    this.source = source;
    this.cookie = '';
    this.authenticatedAt = 0;
  }

  session(): string {
    return this.cookie;
  }

  resumeSession(cookie: string): void {
    this.cookie = cookie;
    this.authenticatedAt = Date.now();
  }

  private fileRoute(path: string): string {
    const params: Record<string, string> = { 'source': this.source, 'path': path };
    return '/api/resources?' + query(params);
  }

  private async request(method: http.RequestMethod, route: string, headers: Record<string, string> = {},
    body?: string | ArrayBuffer, transfer?: TransferControl, sent?: (bytes: number) => void): Promise<http.HttpResponse> {
    await transfer?.waitUntilActive();
    if (this.cookie) {
      headers['Cookie'] = this.cookie;
    }
    const handle = http.createHttp();
    if (transfer) {
      transfer.request = handle;
    }
    try {
      if (sent) {
        handle.on('dataSendProgress', (info: http.DataSendProgressInfo) => { sent(info.sendSize); });
      }
      const response = handle.request(this.server + route, {
        method: method, header: headers, extraData: body, expectDataType: http.HttpDataType.STRING,
        usingCache: false, connectTimeout: 10000, readTimeout: 60000
      });
      const result = transfer ? await transfer.untilInterrupted(response) : await response;
      transfer?.check();
      checkStatus(result.responseCode);
      return result;
    } finally {
      if (transfer) {
        transfer.releaseRequest(handle);
      } else {
        handle.destroy();
      }
    }
  }

  async login(username: string, password: string, otp: string): Promise<void> {
    this.cookie = '';
    const params: Record<string, string> = { 'username': username };
    const reply = await this.request(http.RequestMethod.POST, '/api/auth/login?' + query(params),
      { 'X-Password': encodeURIComponent(password), 'X-Secret': otp });
    const cookie = readSessionCookie(reply.cookies, reply.header, this.server.toLowerCase().startsWith('https://'));
    if (!cookie) {
      if (/^\s*<(?:!doctype\s+html\b|html\b)/i.test(reply.result as string)) {
        throw new Error('服务器返回了网页。请确认此地址可以访问 FileBrowser 的登录 API。');
      }
      throw new Error('服务器未返回登录会话。');
    }
    this.cookie = cookie;
    this.authenticatedAt = Date.now();
  }

  async renewIfNeeded(): Promise<void> {
    if (this.cookie && Date.now() - this.authenticatedAt > 30 * 60 * 1000) {
      await this.renewSession();
    }
  }

  async renewSession(): Promise<void> {
    const reply = await this.request(http.RequestMethod.POST, '/api/auth/renew');
    const cookie = readSessionCookie(reply.cookies, reply.header, this.server.toLowerCase().startsWith('https://'));
    if (cookie) {
      this.resumeSession(cookie);
    }
  }

  async logout(): Promise<void> {
    try {
      await this.request(http.RequestMethod.POST, '/api/auth/logout');
    } finally {
      this.cookie = '';
    }
  }

  async list(path: string): Promise<FileItem[]> {
    await this.renewIfNeeded();
    const reply = await this.request(http.RequestMethod.GET, this.fileRoute(path) + '&skipExtendedAttrs=true');
    const listing = JSON.parse(reply.result as string) as Listing;
    const result: FileItem[] = [];
    (listing.folders ?? []).forEach((item: RawItem) => result.push(this.makeItem(path, item, true)));
    (listing.files ?? []).forEach((item: RawItem) => result.push(this.makeItem(path, item, false)));
    return result;
  }

  async search(term: string, folder: string = ''): Promise<FileItem[]> {
    await this.renewIfNeeded();
    const params: Record<string, string> = { 'query': term, 'sources': this.source, 'limit': '120' };
    const scoped: Record<string, string> = { 'query': term, 'scope': this.source + ':' + folder, 'limit': '120' };
    let relative = false;
    let reply: http.HttpResponse;
    try {
      reply = await this.request(http.RequestMethod.GET, '/api/tools/search?' + query(folder ? scoped : params));
      relative = !!folder;
    } catch (error) {
      if (!folder || !(error instanceof ApiError) || error.status !== 400) {
        throw error as Error;
      }
      reply = await this.request(http.RequestMethod.GET, '/api/tools/search?' + query(params));
    }
    const hits = JSON.parse(reply.result as string) as SearchHit[];
    return (hits ?? []).filter((hit: SearchHit): boolean => hit.source === this.source && hit.path !== '/')
      .map((hit: SearchHit): FileItem => {
        const path = (relative ? folder : '/') + hit.path.replace(/^\/+|\/+$/g, '');
        const directory = hit.type === 'directory';
        return {
          name: path.slice(path.lastIndexOf('/') + 1), path: path + (directory ? '/' : ''),
          directory: directory, size: hit.size ?? 0, modified: hit.modified ?? '', mime: hit.type ?? ''
        };
      });
  }

  private makeItem(path: string, item: RawItem, directory: boolean): FileItem {
    return {
      name: item.name, path: childPath(path, item.name, directory), directory: directory,
      mime: item.type ?? '', size: item.size ?? 0, modified: item.modified ?? ''
    };
  }

  async createFolder(path: string): Promise<void> {
    await this.request(http.RequestMethod.POST, this.fileRoute(path) + '&isDir=true&override=false');
  }

  async listShares(): Promise<ShareLink[]> {
    await this.renewIfNeeded();
    const reply = await this.request(http.RequestMethod.GET, '/api/share/list');
    return (JSON.parse(reply.result as string) as ShareLink[] | null) ?? [];
  }

  async createShare(item: FileItem, days: number): Promise<ShareLink> {
    await this.renewIfNeeded();
    const body: ShareRequest = {
      path: item.path, source: this.source, expires: String(days), unit: 'days',
      allowCreate: false, allowModify: false, allowDelete: false, allowReplacements: false
    };
    const response = await this.request(http.RequestMethod.POST, '/api/share',
      { 'Content-Type': 'application/json' }, JSON.stringify(body));
    const result = JSON.parse(response.result as string) as ShareLink;
    if (!result.hash) {
      throw new Error('服务器未返回分享链接，请在分享管理里查看。');
    }
    return result;
  }

  shareUrl(share: ShareLink): string {
    const url = share.shareURL;
    return url && /^https?:\/\//i.test(url) ? url :
      this.server + '/public/share/' + encodeURIComponent(share.hash);
  }

  async revokeShare(hash: string): Promise<void> {
    await this.renewIfNeeded();
    await this.request(http.RequestMethod.DELETE, '/api/share?' + query({ 'hash': hash }));
  }

  async createFile(path: string, content: string = ''): Promise<void> {
    const headers: Record<string, string> = { 'Content-Type': 'application/octet-stream' };
    const bytes = new util.TextEncoder().encodeInto(content);
    await this.request(http.RequestMethod.POST, this.fileRoute(path) + '&override=false', headers, bytes.buffer);
  }

  async remove(item: FileItem): Promise<void> {
    await this.request(http.RequestMethod.DELETE, this.fileRoute(item.path));
  }

  async move(items: FileItem[], destinations: string[], action: string, overwrite: boolean = false,
    preserveExisting: boolean = false): Promise<void> {
    await this.renewIfNeeded();
    const entries = items.map((item: FileItem, index: number): MoveItem => ({
      fromSource: this.source, toSource: this.source, fromPath: item.path, toPath: destinations[index]
    }));
    const body: MoveRequest = { action: action, items: entries, overwrite: overwrite, rename: preserveExisting };
    const headers: rcp.RequestHeaders = { 'Content-Type': 'application/json' };
    if (this.cookie) {
      headers['Cookie'] = this.cookie;
    }
    const session = rcp.createSession();
    try {
      const request = new rcp.Request(this.server + '/api/resources', 'PATCH', headers, JSON.stringify(body));
      const reply = await session.fetch(request);
      if (reply.statusCode === 207 || reply.statusCode === 500) {
        let result: OperationResult | undefined;
        try {
          result = JSON.parse(reply.toString() ?? '{}') as OperationResult;
        } catch {
          // A proxy may return an HTML error page.
        }
        const failed = result?.failed ?? [];
        if (failed.length) {
          throw new Error(items.length === 1 ? moveFailure(failed[0].message ?? '') :
            failed.length + ' 项操作失败，请刷新查看结果。');
        }
      }
      checkStatus(reply.statusCode);
    } finally {
      session.close();
    }
  }

  async previewText(item: FileItem): Promise<string> {
    const reply = await this.request(http.RequestMethod.GET, this.fileRoute(item.path) + '&content=true');
    const listing = JSON.parse(reply.result as string) as Listing;
    if (listing.content === undefined) {
      throw new Error('服务器没有提供文本预览。');
    }
    return listing.content;
  }

  async sha256(item: FileItem): Promise<string> {
    await this.renewIfNeeded();
    const reply = await this.request(http.RequestMethod.GET, this.fileRoute(item.path) + '&checksum=sha256');
    const listing = JSON.parse(reply.result as string) as Listing;
    const digest = listing.checksums?.['sha256'] ?? '';
    if (!/^[a-f0-9]{64}$/i.test(digest)) {
      throw new Error('服务器没有返回有效的 SHA-256 校验值。');
    }
    return digest.toLowerCase();
  }

  async saveText(item: FileItem, content: string): Promise<void> {
    await this.renewIfNeeded();
    const headers: Record<string, string> = { 'Content-Type': 'text/plain; charset=utf-8' };
    await this.request(http.RequestMethod.PUT, this.fileRoute(item.path), headers, content);
  }

  async archive(items: FileItem[], destination: string): Promise<void> {
    const body: ArchiveRequest = {
      fromSource: this.source, paths: items.map((item: FileItem): string => item.path),
      destination: destination, format: 'zip'
    };
    await this.archiveRequest('/api/resources/archive', body);
  }

  async extract(item: FileItem, destination: string): Promise<void> {
    const body: ArchiveRequest = { fromSource: this.source, path: item.path, destination: destination };
    await this.archiveRequest('/api/resources/unarchive', body);
  }

  private async archiveRequest(route: string, body: ArchiveRequest): Promise<void> {
    await this.renewIfNeeded();
    await this.request(http.RequestMethod.POST, route, { 'Content-Type': 'application/json' }, JSON.stringify(body));
  }

  async upload(uri: string, path: string, replace: boolean, transfer: TransferControl,
    progress: (fraction: number) => void, bytesChanged?: (done: number, total: number) => void): Promise<void> {
    await transfer.waitUntilActive();
    await this.renewIfNeeded();
    try {
      await this.uploadAttempt(uri, path, replace, transfer, progress, bytesChanged);
    } catch (error) {
      if (!(error instanceof RestartUpload)) {
        throw error as Error;
      }
      await this.uploadAttempt(uri, path, replace, transfer, progress, bytesChanged);
    }
  }

  private async uploadAttempt(uri: string, path: string, replace: boolean, transfer: TransferControl,
    progress: (fraction: number) => void, bytesChanged?: (done: number, total: number) => void): Promise<void> {
    await transfer.waitUntilActive();
    const input = await fs.open(uri, fs.OpenMode.READ_ONLY);
    try {
      const total = (await fs.stat(input.fd)).size;
      bytesChanged?.(0, total);
      progress(0);
      const route = this.fileRoute(path) + '&override=' + String(replace);
      const block = 2 * 1024 * 1024;
      if (total <= block) {
        const bytes = await this.readExactly(input.fd, total);
        await this.request(http.RequestMethod.POST, route, { 'Content-Type': 'application/octet-stream' },
          bytes, transfer, (sent: number) => { bytesChanged?.(Math.min(sent, total), total); });
        bytesChanged?.(total, total);
        progress(1);
        return;
      }
      const session = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2);
      const generation = transfer.pauses;
      for (let offset = 0; offset < total;) {
        const bytes = await this.readExactly(input.fd, Math.min(block, total - offset));
        await transfer.waitUntilActive();
        if (generation !== transfer.pauses) {
          throw new RestartUpload();
        }
        const headers: Record<string, string> = {
          'Content-Type': 'application/octet-stream',
          'X-File-Chunk-Offset': String(offset),
          'X-File-Total-Size': String(total),
          'X-File-Upload-Session': session
        };
        try {
          await this.request(http.RequestMethod.POST, route + '&_chunkSeq=' + String(offset), headers, bytes, transfer,
            (sent: number) => { bytesChanged?.(offset + Math.min(sent, bytes.byteLength), total); });
        } catch (error) {
          if (!transfer.cancelled && generation !== transfer.pauses && offset + bytes.byteLength < total &&
            !(error instanceof ApiError)) {
            throw new RestartUpload();
          }
          throw error as Error;
        }
        offset += bytes.byteLength;
        bytesChanged?.(offset, total);
        progress(offset / total);
      }
    } finally {
      await fs.close(input);
    }
  }

  private async readExactly(fd: number, size: number): Promise<ArrayBuffer> {
    const result = new Uint8Array(size);
    let offset = 0;
    while (offset < size) {
      const chunk = new ArrayBuffer(size - offset);
      const count = await fs.read(fd, chunk);
      if (count <= 0) {
        throw new Error('读取本地文件时文件大小发生了变化。');
      }
      result.set(new Uint8Array(chunk, 0, count), offset);
      offset += count;
    }
    return result.buffer;
  }

  async download(items: FileItem[], tempPath: string, transfer: TransferControl,
    progress: (fraction: number) => void, bytesChanged?: (done: number, total: number) => void): Promise<void> {
    await transfer.waitUntilActive();
    await this.renewIfNeeded();
    for (;;) {
      await transfer.waitUntilActive();
      const generation = transfer.pauses;
      try {
        await this.downloadAttempt(items, tempPath, transfer, progress, bytesChanged);
        return;
      } catch (error) {
        if (transfer.cancelled || generation === transfer.pauses ||
          (transfer.interruptedAt <= generation && !temporaryFileError(error as Error))) {
          throw error as Error;
        }
      }
    }
  }

  private async downloadAttempt(items: FileItem[], tempPath: string, transfer: TransferControl,
    progress: (fraction: number) => void, bytesChanged?: (done: number, total: number) => void): Promise<void> {
    await transfer.waitUntilActive();
    progress(0);
    bytesChanged?.(0, 0);
    const args = items.map((item: FileItem): string => 'file=' + encodeURIComponent(item.path)).join('&');
    const params: Record<string, string> = { 'source': this.source, 'algo': 'zip' };
    const route = '/api/resources/download?' + query(params) + '&' + args;
    const headers: Record<string, string> = {};
    if (this.cookie) {
      headers['Cookie'] = this.cookie;
    }
    const output = await fs.open(tempPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    let handle: http.HttpRequest | undefined;
    let saveError = false;
    try {
      await transfer.waitUntilActive();
      handle = http.createHttp();
      transfer.request = handle;
      transfer.interruptOnPause = true;
      handle.on('dataReceive', (bytes: ArrayBuffer): void => {
        if (saveError || transfer.cancelled) {
          return;
        }
        try {
          let written = 0;
          while (written < bytes.byteLength) {
            const value = fs.writeSync(output.fd, written ? bytes.slice(written) : bytes);
            if (value <= 0) {
              saveError = true;
              break;
            }
            written += value;
          }
        } catch {
          saveError = true;
        }
      });
      handle.on('dataReceiveProgress', (info: http.DataReceiveProgressInfo): void => {
        bytesChanged?.(info.receiveSize, info.totalSize);
        if (info.totalSize > 0) {
          progress(Math.min(0.99, info.receiveSize / info.totalSize));
        }
      });
      const response = await transfer.untilInterrupted(handle.requestInStream(this.server + route, {
        method: http.RequestMethod.GET, header: headers, usingCache: false,
        connectTimeout: 10000, readTimeout: 30 * 60 * 1000
      }));
      transfer.check();
      checkStatus(response);
      if (saveError) {
        throw new Error('写入本地缓存失败，请检查手机存储空间。');
      }
      progress(1);
    } finally {
      transfer.interruptOnPause = false;
      if (handle) {
        transfer.releaseRequest(handle);
      }
      await fs.close(output);
    }
  }
}

class RestartUpload extends Error {
  constructor() {
    super('上传已暂停，服务器需要重新接收这个文件。请重试。');
  }
}

export class TransferControl {
  request?: http.HttpRequest;
  cancelled: boolean = false;
  pauses: number = 0;
  interruptedAt: number = 0;
  interruptOnPause: boolean = false;
  private foreground: boolean = true;
  private backgroundAllowed: boolean = false;
  private waiters: (() => void)[] = [];
  private interrupt?: (error: Error) => void;

  get paused(): boolean {
    return !this.foreground && !this.backgroundAllowed;
  }

  setAvailability(foreground: boolean, backgroundAllowed: boolean): void {
    const wasPaused = this.paused;
    this.foreground = foreground;
    this.backgroundAllowed = backgroundAllowed;
    if (!wasPaused && this.paused) {
      this.pauses++;
      const request = this.request;
      if (request && this.interruptOnPause) {
        this.interruptedAt = this.pauses;
        this.interrupt?.(new Error('传输已暂停。'));
        this.releaseRequest(request);
      }
    }
    this.wake();
  }

  async waitUntilActive(): Promise<void> {
    this.check();
    while (this.paused) {
      await this.waitForChange();
      this.check();
    }
  }

  async waitUntilForeground(): Promise<void> {
    this.check();
    while (!this.foreground) {
      await this.waitForChange();
      this.check();
    }
  }

  private waitForChange(): Promise<void> {
    return new Promise<void>((resolve: () => void) => { this.waiters.push(resolve); });
  }

  private wake(): void {
    const waiters = this.waiters;
    this.waiters = [];
    waiters.forEach((resolve: () => void) => { resolve(); });
  }

  cancel(): void {
    this.cancelled = true;
    this.interrupt?.(new Error('已取消传输。'));
    const request = this.request;
    if (request) {
      this.releaseRequest(request);
    }
    this.wake();
  }

  async untilInterrupted<T>(response: Promise<T>): Promise<T> {
    const aborted = new Promise<T>((_resolve, reject: (error: Error) => void) => { this.interrupt = reject; });
    try {
      return await Promise.race([response, aborted]);
    } finally {
      this.interrupt = undefined;
    }
  }

  releaseRequest(request: http.HttpRequest): void {
    if (this.request === request) {
      this.request = undefined;
      request.destroy();
    }
  }

  check(): void {
    if (this.cancelled) {
      throw new Error('已取消传输。');
    }
  }
}
