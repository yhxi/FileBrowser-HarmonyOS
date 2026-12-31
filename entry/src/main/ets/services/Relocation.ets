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

export interface RelocationStep {
  item: FileItem;
  destination: string;
  action: string;
  reason: string;
}

export function planRelocation(items: FileItem[], listing: FileItem[], folder: string, policy: string): RelocationStep[] {
  const existing = new Map<string, FileItem>();
  listing.forEach((item: FileItem) => { existing.set(item.name, item); });
  const used = new Set<string>(existing.keys());
  const added = new Set<string>();
  const picked = new Set<string>(items.map((item: FileItem): string => item.path));
  return items.map((item: FileItem): RelocationStep => {
    let name = item.name;
    let action = 'write';
    let reason = '';
    if (used.has(name)) {
      const target = existing.get(name);
      if (policy === 'skip') {
        action = 'skip';
      } else if (policy === 'keep') {
        name = freeDestinationName(item, used);
        action = 'rename';
      } else if (policy === 'replace' && target && !target.directory && !item.directory &&
        !added.has(name) && !picked.has(target.path)) {
        action = 'replace';
      } else {
        action = 'blocked';
        reason = '此项无法安全替换，可选择保留两份。';
      }
    }
    if (action !== 'skip' && action !== 'blocked') {
      used.add(name);
      added.add(name);
    }
    return { item: item, destination: childPath(folder, name, item.directory), action: action, reason: reason };
  });
}

export function sameRelocationTargets(plan: RelocationStep[], previous: FileItem[], current: FileItem[]): boolean {
  const paths = new Set<string>(plan.map((step: RelocationStep): string => step.destination.replace(/\/$/, '')));
  const before = previous.filter((item: FileItem): boolean => paths.has(item.path.replace(/\/$/, '')));
  const after = current.filter((item: FileItem): boolean => paths.has(item.path.replace(/\/$/, '')));
  return before.length === after.length && before.every((item: FileItem): boolean =>
    after.some((next: FileItem): boolean => next.path === item.path && next.size === item.size &&
      next.modified === item.modified && next.directory === item.directory));
}
