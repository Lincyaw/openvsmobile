// The separator check keeps a sibling like /srv/workroot outside /srv/work.
import { sep } from "node:path";

/// `true` when `target` is the directory `root` itself OR strictly
/// inside it. Both arguments must already be normalized (and ideally
/// realpath-resolved) — this helper performs no lexical normalization
/// of its own; callers that pass un-resolved paths get whatever string
/// comparison their inputs deserve.
export function pathIsInside(target: string, root: string): boolean {
  if (target === root) return true;
  // Trailing-separator guard prevents `/srv/work` matching `/srv/workroot`.
  const rootWithSep = root.endsWith(sep) ? root : root + sep;
  return target.startsWith(rootWithSep);
}
