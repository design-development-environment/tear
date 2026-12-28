import { readFileSync } from "node:fs";
import { resolve, dirname } from "node:path";

/**
 * Resolves local `../_shared/*.ts` imports into a self-contained single-file TypeScript
 * string for Supabase Management API deployment (`SUPABASE_DEPLOY_FUNCTION`).
 */
export function bundleEdgeFunctionSingleFile(entryPath) {
  const absEntry = resolve(entryPath);
  const src = readFileSync(absEntry, "utf8");
  const sharedChunks = [];
  const seen = new Set();

  const importRe =
    /^import\s+(?:type\s+)?(?:\{[^}]*\}|\*\s+as\s+\w+|\w+)\s+from\s+["'](\.\.\/_shared\/[^"']+)["'];?\s*$/gm;
  const body = src.replace(importRe, (_full, relPath) => {
    const absShared = resolve(dirname(absEntry), relPath);
    if (!seen.has(absShared)) {
      seen.add(absShared);
      let sharedSrc = readFileSync(absShared, "utf8");
      sharedSrc = sharedSrc.replace(
        /^export\s+(?=(?:async\s+)?function|const|class|type|interface)/gm,
        "",
      );
      sharedChunks.push(`// --- bundled from ${relPath} ---\n${sharedSrc}`);
    }
    return "";
  });

  const combined = [...sharedChunks, `// --- entrypoint ---\n${body}`].join("\n\n");
  const extImports = new Set();
  const extImportRe = /^import\s+[^\n;]+from\s+["'](?:https?:\/\/|npm:|node:)[^"']+["'];?\s*$/gm;
  const withoutExt = combined.replace(extImportRe, (line) => {
    extImports.add(line.trim());
    return "";
  });

  return `${Array.from(extImports).join("\n")}\n\n${withoutExt.trim()}\n`;
}

if (process.argv[2]) {
  process.stdout.write(bundleEdgeFunctionSingleFile(process.argv[2]));
}
