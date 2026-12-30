import { FileItem, childPath } from './FileService';

export interface Breadcrumb {
  name: string;
  path: string;
}

export const FILE_TYPES: string[] = ['全部', '文件夹', '图片', '视频', '音频', '文档', '压缩包'];

export function isArchive(name: string): boolean {
  return /\.(zip|tar\.gz|tgz)$/i.test(name);
}

export function nameParts(name: string): string[] {
  const compound = name.match(/\.(?:tar\.gz|tar\.bz2|tar\.xz)$/i);
  const dot = compound ? name.length - compound[0].length : name.lastIndexOf('.');
  if (dot <= 0 || name.length - dot > 12) {
    return [name, ''];
  }
  return [name.slice(0, dot), name.slice(dot)];
}

export function availableName(name: string, number: number): string {
  const parts = nameParts(name);
  return parts[0] + ' (' + number + ')' + parts[1];
}

export function fileType(item: FileItem): string {
  if (item.directory) {
    return '文件夹';
  }
  if (item.mime.startsWith('image/') || /\.(jpe?g|png|gif|webp|heic|bmp|svg)$/i.test(item.name)) {
    return '图片';
  }
  if (item.mime.startsWith('video/') || /\.(mp4|mkv|mov|avi|webm|m4v)$/i.test(item.name)) {
    return '视频';
  }
  if (item.mime.startsWith('audio/') || /\.(mp3|m4a|wav|flac|aac|ogg)$/i.test(item.name)) {
    return '音频';
  }
  if (/\.(zip|tar|tgz|gz|rar|7z|bz2|xz)$/i.test(item.name)) {
    return '压缩包';
  }
  if (item.mime.startsWith('text/') || /\.(pdf|md|txt|csv|docx?|xlsx?|pptx?|json|ya?ml|rtf|epub)$/i.test(item.name)) {
    return '文档';
  }
  return '其他';
}

export function breadcrumbs(source: string, path: string): Breadcrumb[] {
  const result: Breadcrumb[] = [{ name: source, path: '/' }];
  let current = '/';
  for (const part of path.split('/')) {
    if (part) {
      current = childPath(current, part, true);
      result.push({ name: part, path: current });
    }
  }
  return result;
}

export function displayFiles(items: FileItem[], term: string, type: string, sort: string,
  reversed: boolean): FileItem[] {
  const needle = term.trim().toLowerCase();
  const matches = items.filter((item: FileItem): boolean =>
    (!needle || item.name.toLowerCase().includes(needle)) && (type === '全部' || type === fileType(item)));
  if (sort === '访问顺序') {
    return matches;
  }
  return matches.sort((left: FileItem, right: FileItem): number => {
    if (left.directory !== right.directory) {
      return left.directory ? -1 : 1;
    }
    let order = 0;
    if (sort === '最新') {
      order = right.modified.localeCompare(left.modified);
    } else if (sort === '大小') {
      order = right.size - left.size;
    }
    return (reversed ? -1 : 1) * (order || left.name.localeCompare(right.name, 'zh'));
  });
}
