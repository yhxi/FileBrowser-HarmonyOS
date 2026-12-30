import { FileItem, childPath, parentPath } from './FileService';
import { nameParts, fileType } from './Library';

export interface TypeCount {
  label: string;
  count: number;
}

export interface DirectorySummary {
  files: number;
  folders: number;
  bytes: number;
  types: TypeCount[];
}

export interface RenameTarget {
  item: FileItem;
  name: string;
  path: string;
}

export function validName(name: string): boolean {
  return name.length > 0 && name.length <= 220 && name !== '.' && name !== '..' &&
    !/[\/\\\u0000-\u001f]/.test(name);
}

export function filterAdvanced(items: FileItem[], days: number, minimumBytes: number,
  now: number = Date.now()): FileItem[] {
  const cutoff = now - days * 24 * 60 * 60 * 1000;
  return items.filter((item: FileItem): boolean =>
    (days === 0 || Date.parse(item.modified) >= cutoff) &&
    (minimumBytes === 0 || (!item.directory && item.size >= minimumBytes)));
}

export function summarize(items: FileItem[]): DirectorySummary {
  const summary: DirectorySummary = { files: 0, folders: 0, bytes: 0, types: [] };
  const counts = new Map<string, number>();
  for (const item of items) {
    if (item.directory) {
      summary.folders++;
    } else {
      summary.files++;
      summary.bytes += item.size;
      const kind = fileType(item);
      counts.set(kind, (counts.get(kind) ?? 0) + 1);
    }
  }
  counts.forEach((count: number, label: string) => { summary.types.push({ label: label, count: count }); });
  return summary;
}

function cell(value: string): string {
  const text = /^[\s]*[=+@-]/.test(value) || /^[\t\r\n]/.test(value) ? "'" + value : value;
  return '"' + text.replace(/"/g, '""') + '"';
}

export function fileCsv(items: FileItem[]): string {
  const lines = ['名称,类型,字节数,修改时间,服务器路径'];
  for (const item of items) {
    const fields: string[] = [item.name, item.directory ? '文件夹' : item.mime || '文件',
      item.directory ? '' : String(item.size), item.modified, item.path];
    lines.push(fields.map(cell).join(','));
  }
  return '\uFEFF' + lines.join('\r\n') + '\r\n';
}

export function buildRenames(items: FileItem[], prefix: string, numbered: boolean): RenameTarget[] {
  const base = prefix.trim();
  if (!validName(base)) {
    throw new Error('请输入有效的名称前缀。');
  }
  const proposed: RenameTarget[] = [];
  const unique = new Set<string>();
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    if (item.directory) {
      throw new Error('批量重命名只适用于文件。');
    }
    const name = numbered ? base + String(i + 1).padStart(3, '0') + nameParts(item.name)[1] : base + item.name;
    if (!validName(name)) {
      throw new Error('新文件名过长或包含无效字符。');
    }
    const target = childPath(parentPath(item.path), name);
    if (unique.has(target.toLowerCase())) {
      throw new Error('生成了重复的文件名，请修改前缀。');
    }
    unique.add(target.toLowerCase());
    if (item.path !== target) {
      proposed.push({ item: item, name: name, path: target });
    }
  }
  return proposed;
}
