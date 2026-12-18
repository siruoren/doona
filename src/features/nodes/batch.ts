import type {Translator} from '../../i18n';
import {nodeFormReason, nodeLinkError} from './view';

// dae 强制节点名为 1-64 个字母/数字/_/./-；片段里常见的 emoji 旗帜、竖线、
// 空格、方括号等全部替换为 '-'，合并连续、掐头去尾、截断到 64。
function writableName(base: string): string {
  return base
    .replace(/[^0-9A-Za-z._-]+/g, '-')
    .replace(/-{2,}/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 64)
    .replace(/-+$/g, '');
}

export function parseNodeLinks(value: string, existing: string[], t: Translator, schemes?: readonly string[] | null) {
  const links = value
    .split(/\r?\n/)
    .map(line => line.trim())
    .filter(Boolean);
  const used = new Set(existing);
  // 订阅解析可达上千条：一次一条 POST，不受单请求体限制，上限放宽到 2000。
  const rows = links.slice(0, 2000).map((link, id) => {
    let name = '',
      host = '';
    try {
      host = new URL(link).hostname;
    } catch {}
    try {
      name = decodeURIComponent(link.split('#').slice(1).join('#')).trim();
    } catch {}
    const base = writableName(name) || writableName(host) || 'node';
    name = base;
    for (let suffix = 2; used.has(name); suffix++) name = `${base}-${suffix}`;
    used.add(name);
    const error = nodeLinkError(link, t, schemes) ?? nodeFormReason('node', name, link, t);
    const errorSummary = !error
      ? null
      : error === t('nodes.linkInvalid')
        ? t('nodes.batchLinkInvalid')
        : error === t('config.unquotable')
          ? t('nodes.batchUnquotable')
          : error === t('nodes.nameMissing')
            ? error
            : t('nodes.batchLinkTooLong');
    return {id: String(id), link, name, scheme: link.split(':', 1)[0], error, errorSummary};
  });
  return {rows, multiple: links.length > 1, error: links.length > 2000 ? t('nodes.batchLimit') : null};
}

// 订阅内容 → 节点链接列表：无 scheme 的内容按 base64（含 URL-safe 变体）尝试
// 解码，再提取 dae 支持的代理协议链接（https 订阅地址本身不算节点，排除）。
export function extractSubscriptionLinks(content: string): string[] {
  let body = content.trim();
  if (body && !body.includes('://')) {
    try {
      const compact = body.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
      const decoded = atob(compact + '='.repeat((4 - (compact.length % 4)) % 4));
      const text = new TextDecoder().decode(Uint8Array.from(decoded, c => c.charCodeAt(0)));
      if (text.includes('://')) body = text;
    } catch {}
  }
  const seen = new Set<string>();
  const links: string[] = [];
  for (const link of body.match(/(?:vless|vmess|trojan|ss|ssr|socks[45]|tuic|juicity|hysteria2|anytls):\/\/[^\s<>"]+/g) ?? []) {
    if (!seen.has(link)) {
      seen.add(link);
      links.push(link);
    }
  }
  return links;
}
