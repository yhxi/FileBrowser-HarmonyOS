import { FileItem, childPath } from './FileService';
import { availableName } from './Library';

export function relocationItems(items: FileItem[]): FileItem[] {
  const picked = new Set<string>();
  return items.filter((item: FileItem): boolean => {
    if (picked.has(item.path) || items.some((parent: FileItem): boolean =>
      parent.directory && parent.path !== item.path && item.path.startsWith(parent.path))) {
      return false;
    }
    picked.add(item.path);
    return true;
  });
}

export function invalidDestination(folder: string, items: FileItem[], action: string): boolean {
  return items.some((item: FileItem): boolean =>
    (item.directory && folder.startsWith(item.path)) ||
    (action === 'move' && childPath(folder, item.name, item.directory) === item.path));
}

export function relocationConflicts(items: FileItem[], existing: FileItem[]): FileItem[] {
  const used = new Set<string>(existing.map((item: FileItem): string => item.name));
  return items.filter((item: FileItem): boolean => {
    const conflict = used.has(item.name);
    used.add(item.name);
    return conflict;
  });
}

export function freeDestinationName(item: FileItem, used: Set<string>): string {
  for (let suffix = 2; suffix <= used.size + 2; suffix++) {
    const proposed = item.directory ? item.name + ' (' + suffix + ')' : availableName(item.name, suffix);
    if (!used.has(proposed)) {
      return proposed;
    }
  }
  throw new Error('可用的副本名称已用完。');
}
