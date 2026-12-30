import { preferences } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { FileItem } from './FileService';

export interface OfflineEntry {
  id: string;
  file: FileItem;
  savedAt: number;
  bytes: number;
}

export class OfflineStore {
  private readonly root: string;
  private readonly store: preferences.Preferences;
  private readonly key: string;

  constructor(root: string, store: preferences.Preferences, scope: string) {
    this.root = root;
    this.store = store;
    this.key = 'offline:' + scope;
  }

  read(): OfflineEntry[] {
    const saved = this.store.getSync(this.key, '') as string;
    return saved ? JSON.parse(saved) as OfflineEntry[] : [];
  }

  private folder(id: string): string {
    if (!/^\d{10,16}-[a-z0-9]{1,20}$/.test(id)) {
      throw new Error('此离线文件的记录无效。');
    }
    return this.root + '/offline-' + id;
  }

  path(entry: OfflineEntry): string {
    const name = entry.file.name.replace(/[\/\\\u0000-\u001f]/g, '_');
    return this.folder(entry.id) + '/' + (name && name !== '.' && name !== '..' ? name : '文件');
  }

  async prepare(file: FileItem): Promise<OfflineEntry> {
    const savedAt = Date.now();
    const id = savedAt + '-' + Math.random().toString(36).slice(2, 12);
    const entry: OfflineEntry = { id: id, file: file, savedAt: savedAt, bytes: 0 };
    await fs.mkdir(this.folder(id));
    return entry;
  }

  private async persist(entries: OfflineEntry[], previous: OfflineEntry[]): Promise<void> {
    this.store.putSync(this.key, JSON.stringify(entries));
    try {
      await this.store.flush();
    } catch (error) {
      this.store.putSync(this.key, JSON.stringify(previous));
      throw error as Error;
    }
  }

  async save(entry: OfflineEntry): Promise<OfflineEntry[]> {
    entry.bytes = (await fs.stat(this.path(entry))).size;
    const previous = this.read();
    const records = previous.filter((existing: OfflineEntry): boolean => existing.file.path !== entry.file.path);
    await this.persist([entry, ...records], previous);
    for (const replaced of previous) {
      if (replaced.file.path === entry.file.path) {
        await this.discard(replaced);
      }
    }
    return [entry, ...records];
  }

  async remove(entry: OfflineEntry): Promise<OfflineEntry[]> {
    const previous = this.read();
    const target = previous.find((record: OfflineEntry): boolean => record.id === entry.id);
    if (!target) {
      return previous;
    }
    const path = this.path(target);
    if (await fs.access(path).catch(() => false)) {
      await fs.unlink(path);
    }
    const next = previous.filter((existing: OfflineEntry): boolean => existing.id !== entry.id);
    await this.persist(next, previous);
    await fs.rmdir(this.folder(target.id)).catch(() => {});
    return next;
  }

  async discard(entry: OfflineEntry): Promise<void> {
    await fs.unlink(this.path(entry)).catch(() => {});
    await fs.rmdir(this.folder(entry.id)).catch(() => {});
  }
}
