/**
 * Sub-Store 通用「自动 hosts 重写 + 私有 DNS 解析」二合一脚本（适用于 Sub-Store v2.44.1+）
 * 零手动维护：自动从机场原始订阅 (context.raw) 读取：
 *   1) 顶层 hosts: 区块（兼容 LinkCube / WestData / FlowerCloud 等通过 hosts 换入口的机场）
 *   2) dns.proxy-server-nameserver-policy / dns.nameserver-policy / 私有 dns.proxy-server-nameserver
 *      （兼容 CTC2 / 守候网络 等私有 DoH 机场，不暴露个人 UUID Token）
 */

// 可选配置
const USE_LOON_SERVER_DNS = true; // true: Loon 输出节点级 server-dns 动态解析；false: Loon 也统一解析为 IP
const RECORD_TYPE = 'A';          // 'A' (IPv4) 或 'AAAA' (IPv6)
const TIMEOUT = 5000;             // 单次 DoH 超时（ms）
const CONCURRENCY = 6;            // 同时解析的域名并发数
const CACHE_TTL = 60 * 1000;      // DoH 短缓存 60 秒（适配 10s~30s 短 TTL 机场）
const SKIP_CERT_VERIFY = false;   // 若某机场私有 DoH 使用自签名证书导致报错，改为 true

// 公共 DNS 列表（避免误把普通机场的公共 DNS 当成私有 DNS）
const PUBLIC_DNS_HOSTS = new Set([
  '223.5.5.5', '223.6.6.6', '119.29.29.29', '119.28.28.28',
  '180.76.76.76', '114.114.114.114', '114.114.115.115',
  '1.1.1.1', '1.0.0.1', '8.8.8.8', '8.8.4.4', '9.9.9.9',
  'dns.alidns.com', 'doh.pub', 'dns.pub', 'dot.pub', 'dns.dnspod.cn',
  'dns.google', 'dns.cloudflare.com', 'cloudflare-dns.com',
  'dns.quad9.net', 'doh.360.cn', 'doh.dns.sb', 'dns.sb',
]);

function extractTopBlock(lines, keyName) {
  const re = new RegExp(`^${keyName}:(.*)$`);
  const out = [];
  let inSec = false;
  for (const line of lines) {
    if (!inSec) {
      if (re.test(line)) {
        inSec = true;
        out.push(line);
      }
    } else {
      if (/^\S/.test(line) && !/^#/.test(line)) break;
      out.push(line);
    }
  }
  return out;
}

function extractSubBlock(lines, keyName) {
  const re = new RegExp(`^([ \\t]*)${keyName}:(.*)$`);
  const out = [];
  let baseIndent = -1;
  for (const line of lines) {
    if (baseIndent < 0) {
      const m = line.match(re);
      if (m) {
        baseIndent = m[1].length;
        out.push(`${keyName}:${m[2]}`);
      }
    } else {
      if (!line.trim() || /^\s*#/.test(line)) continue;
      const indent = line.match(/^[ \t]*/)[0].length;
      if (indent <= baseIndent) break;
      out.push(line.slice(baseIndent));
    }
  }
  return out.length ? out.join('\n') : '';
}

function isInvalidHostTarget(target) {
  const t = String(target || '').trim().toLowerCase();
  return (
    !t ||
    t === '0.0.0.0' ||
    t === '::' ||
    t === '::1' ||
    t === 'localhost' ||
    /^127\./.test(t) ||
    t.includes('://')
  );
}

function parseDnsEntry(raw) {
  const s = String(raw || '').trim();
  if (!s) return null;
  const hashIdx = s.indexOf('#');
  const url = (hashIdx >= 0 ? s.slice(0, hashIdx) : s).trim();
  const frag = hashIdx >= 0 ? s.slice(hashIdx + 1) : '';
  return {
    url,
    skipCertVerify: SKIP_CERT_VERIFY || /skip-cert-verify\s*=\s*true/i.test(frag),
  };
}

function isIgnoredDns(url) {
  const u = String(url || '').trim().toLowerCase();
  if (!u || u.startsWith('dhcp://') || u === 'system' || u === 'auto') return true;
  try {
    const host = /^(https?|tls|quic|h3|tcp|udp):\/\//i.test(u)
      ? new URL(u).hostname.replace(/^\[|\]$/g, '')
      : u.replace(/:\d+$/, '').replace(/^\[|\]$/g, '');
    if (
      !host ||
      host === 'localhost' ||
      host === '::1' ||
      host === '::' ||
      host === '0.0.0.0' ||
      /^127\./.test(host)
    ) {
      return true; // 忽略 127.0.0.1:7874 等本地回环 DNS
    }
    return PUBLIC_DNS_HOSTS.has(host);
  } catch {
    return false;
  }
}

function extractConfigFromRaw(rawList) {
  const hostsMap = Object.create(null);
  const policy = Object.create(null);
  const defaultPrivateServers = [];
  const list = Array.isArray(rawList) ? rawList : rawList ? [rawList] : [];

  for (const raw of list) {
    if (typeof raw !== 'string') continue;
    const hasHosts = /^hosts:/m.test(raw);
    const hasDns = raw.includes('nameserver-policy') || raw.includes('proxy-server-nameserver');
    if (!hasHosts && !hasDns) continue;

    const lines = raw.split(/\r?\n/);

    // 1. 提取顶层 hosts: 映射
    if (hasHosts) {
      const hostsLines = extractTopBlock(lines, 'hosts');
      if (hostsLines.length > 0) {
        try {
          const parsed = ProxyUtils.yaml.safeLoad(hostsLines.join('\n'));
          const map = parsed?.hosts;
          if (map && typeof map === 'object') {
            for (const [key, val] of Object.entries(map)) {
              const k = String(key || '').trim().toLowerCase().replace(/\.$/, '');
              if (!k || k.includes(':')) continue;
              const targets = (Array.isArray(val) ? val : [val])
                .map((v) => String(v || '').trim())
                .filter((v) => !isInvalidHostTarget(v));
              if (targets.length > 0) {
                hostsMap[k] = targets;
              }
            }
          }
        } catch (e) {
          $substore.error(`[AutoDNS] 解析 hosts 失败: ${e?.message || e}`);
        }
      }
    }

    // 2. 提取顶层 dns: 区块中的私有 DNS
    if (hasDns) {
      const dnsLines = extractTopBlock(lines, 'dns');
      if (dnsLines.length === 0) continue;

      const psnBlock = extractSubBlock(dnsLines, 'proxy-server-nameserver');
      if (psnBlock) {
        try {
          const parsed = ProxyUtils.yaml.safeLoad(psnBlock);
          const arr = Array.isArray(parsed?.['proxy-server-nameserver'])
            ? parsed['proxy-server-nameserver']
            : [];
          for (const item of arr) {
            const entry = parseDnsEntry(item);
            if (entry && !isIgnoredDns(entry.url) && !defaultPrivateServers.some((x) => x.url === entry.url)) {
              defaultPrivateServers.push(entry);
            }
          }
        } catch (e) {
          $substore.error(`[AutoDNS] 解析 proxy-server-nameserver 失败: ${e?.message || e}`);
        }
      }

      for (const key of ['nameserver-policy', 'proxy-server-nameserver-policy']) {
        const block = extractSubBlock(dnsLines, key);
        if (!block) continue;
        try {
          const parsed = ProxyUtils.yaml.safeLoad(block);
          const map = parsed?.[key];
          if (map && typeof map === 'object') {
            for (const [pattern, val] of Object.entries(map)) {
              if (pattern.includes(':')) continue;
              const entries = (Array.isArray(val) ? val : [val])
                .map(parseDnsEntry)
                .filter((e) => e && !isIgnoredDns(e.url));
              if (entries.length > 0) {
                policy[pattern] = entries;
              }
            }
          }
        } catch (e) {
          $substore.error(`[AutoDNS] 解析 ${key} 失败: ${e?.message || e}`);
        }
      }
    }
  }

  return { hostsMap, policy, defaultPrivateServers };
}

function matchDomain(domain, ruleKey) {
  const d = domain.toLowerCase().replace(/\.$/, '');
  return ruleKey.split(',').some((raw) => {
    const p = raw.trim().toLowerCase().replace(/\.$/, '');
    if (!p || p.includes(':')) return false;
    if (p.startsWith('+.')) {
      const base = p.slice(2);
      return d === base || d.endsWith('.' + base);
    }
    if (p.startsWith('.')) return d.endsWith(p);
    if (p.startsWith('*.')) {
      const base = p.slice(2);
      return d.endsWith('.' + base) && !d.slice(0, -(base.length + 1)).includes('.');
    }
    return d === p;
  });
}

function lookupHostTargets(domain, hostsMap) {
  const d = domain.toLowerCase().replace(/\.$/, '');
  if (hostsMap[d]) return hostsMap[d];
  for (const [pattern, targets] of Object.entries(hostsMap)) {
    if (matchDomain(d, pattern)) return targets;
  }
  return null;
}

function resolveHostChain(domain, hostsMap, rrCounter) {
  let current = domain;
  const visited = new Set([current.toLowerCase().replace(/\.$/, '')]);
  for (let hop = 0; hop < 5; hop++) {
    if (ProxyUtils.isIP(current)) break;
    const targets = lookupHostTargets(current, hostsMap);
    if (!targets || targets.length === 0) break;

    const key = current.toLowerCase().replace(/\.$/, '');
    const idx = (rrCounter[key] || 0) % targets.length;
    rrCounter[key] = idx + 1;
    const next = targets[idx];

    const normNext = next.toLowerCase().replace(/\.$/, '');
    if (visited.has(normNext)) break;
    visited.add(normNext);
    current = next;
  }
  return current;
}

function findPrivateDnsServers(domain, policy, defaultPrivateServers) {
  for (const [pattern, entries] of Object.entries(policy)) {
    if (matchDomain(domain, pattern)) return entries;
  }
  return defaultPrivateServers.length > 0 ? defaultPrivateServers : null;
}

function toLoonServerDns(entries) {
  return entries
    .map((e) => e.url.replace(/^udp:\/\//i, ''))
    .filter((u) => /^(https?|quic|h3):\/\//i.test(u) || ProxyUtils.isIP(u.replace(/:\d+$/, '').replace(/^\[|\]$/g, '')));
}

function raceSuccess(promises) {
  return new Promise((resolve, reject) => {
    let failed = 0;
    const errors = [];
    promises.forEach((p, idx) => {
      Promise.resolve(p).then(resolve, (err) => {
        errors[idx] = err;
        if (++failed === promises.length) {
          reject(errors[0] || new Error('全部私有 DoH 解析失败'));
        }
      });
    });
  });
}

async function resolveWithDoH(domain, entries) {
  const dohEntries = entries.filter((e) => /^https?:\/\//i.test(e.url));
  if (!dohEntries.length) throw new Error('无可用的 DoH 服务器');

  const isValidIp = RECORD_TYPE === 'AAAA' ? ProxyUtils.isIPv6 : ProxyUtils.isIPv4;
  const cacheKey = `auto-private-doh:${RECORD_TYPE}:${domain}:${dohEntries.map((e) => e.url).join(',')}`;

  if (CACHE_TTL > 0 && typeof scriptResourceCache !== 'undefined') {
    const cached = scriptResourceCache.get(cacheKey);
    if (Array.isArray(cached) && cached.length > 0) return cached;
  }

  // 多私有 DoH 并发竞速，优先命中延迟最低的服务器
  const ips = await raceSuccess(
    dohEntries.map(async ({ url, skipCertVerify }) => {
      const res = await ProxyUtils.doh({
        url,
        domain,
        type: RECORD_TYPE,
        timeout: TIMEOUT,
        skipCertVerify,
      });
      const list = (res?.answers || [])
        .filter((a) => a && a.type === RECORD_TYPE && a.data && isValidIp(a.data))
        .map((a) => a.data);
      if (list.length === 0) throw new Error(`未返回有效 ${RECORD_TYPE} 记录`);
      return list;
    }),
  );

  if (CACHE_TTL > 0 && typeof scriptResourceCache !== 'undefined') {
    scriptResourceCache.set(cacheKey, ips, CACHE_TTL);
  }
  return ips;
}

async function operator(proxies = [], targetPlatform, context = {}) {
  const { hostsMap, policy, defaultPrivateServers } = extractConfigFromRaw(context.raw);

  // 第 1 步：自动应用原始订阅的 hosts: 入口重写（全客户端通用）
  if (Object.keys(hostsMap).length > 0) {
    const hostRR = Object.create(null);
    let hostCount = 0;
    for (const proxy of proxies) {
      const oldServer = proxy?.server;
      if (!oldServer || ProxyUtils.isIP(oldServer)) continue;
      const newServer = resolveHostChain(oldServer, hostsMap, hostRR);
      if (newServer && newServer !== oldServer) {
        if (proxy.tls && !proxy.sni && proxy.sni !== '' && !proxy.servername) {
          proxy.sni = oldServer;
        }
        proxy._origin_server = oldServer;
        proxy.server = newServer;
        hostCount++;
      }
    }
    if (hostCount > 0) {
      $substore.info(`[AutoDNS] 已按原始 hosts 自动重写 ${hostCount} 个节点入口`);
    }
  }

  // 第 2 步：若原始订阅存在私有 DNS，则继续处理
  if (Object.keys(policy).length === 0 && defaultPrivateServers.length === 0) {
    return proxies;
  }

  // 2a. Loon：写入节点级 server-dns（无需修改 Loon 配置即可动态解析）
  if (USE_LOON_SERVER_DNS && targetPlatform === 'Loon') {
    let count = 0;
    for (const proxy of proxies) {
      const server = proxy?.server;
      if (!server || ProxyUtils.isIP(server)) continue;
      const entries = findPrivateDnsServers(server, policy, defaultPrivateServers);
      if (!entries) continue;
      const loonDns = toLoonServerDns(entries);
      if (loonDns.length > 0) {
        proxy['server-dns'] = loonDns;
        count++;
      }
    }
    $substore.info(`[AutoDNS] 已为 Loon 注入 ${count} 个节点的 server-dns`);
    return proxies;
  }

  // 2b. 软路由 Nikki 及所有其他客户端：多私有 DoH 并发竞速解析为 IP，并轮询分摊多 IP
  if (typeof ProxyUtils?.doh !== 'function') return proxies;

  const taskMap = new Map();
  for (const proxy of proxies) {
    const server = proxy?.server;
    if (!server || proxy['_no-resolve'] || ProxyUtils.isIP(server)) continue;
    const entries = findPrivateDnsServers(server, policy, defaultPrivateServers);
    if (entries && entries.length > 0 && !taskMap.has(server)) {
      taskMap.set(server, entries);
    }
  }

  const resolvedMap = new Map();
  const tasks = [...taskMap.entries()];
  for (let i = 0; i < tasks.length; i += CONCURRENCY) {
    await Promise.all(
      tasks.slice(i, i + CONCURRENCY).map(async ([domain, entries]) => {
        try {
          const ips = await resolveWithDoH(domain, entries);
          resolvedMap.set(domain, ips);
          $substore.info(`[AutoDNS] ${domain} -> ${ips.length} IPs (${ips[0]}...)`);
        } catch (e) {
          $substore.error(`[AutoDNS] ${domain} 解析失败: ${e?.message || e}`);
        }
      }),
    );
  }

  const ipRR = Object.create(null);
  for (const proxy of proxies) {
    const domain = proxy?.server;
    const ips = resolvedMap.get(domain);
    if (!ips || ips.length === 0) continue;

    if (proxy.tls && !proxy.sni && proxy.sni !== '' && !proxy.servername) {
      proxy.sni = domain;
    }
    const idx = (ipRR[domain] || 0) % ips.length;
    ipRR[domain] = idx + 1;

    const ip = ips[idx];
    proxy._domain = domain;
    proxy.server = ip;
    proxy.resolved = true;
    proxy._resolved_ips = ips;
    proxy[RECORD_TYPE === 'AAAA' ? '_IPv6' : '_IPv4'] = ip;
    if (!ProxyUtils.isIP(proxy._IP)) proxy._IP = ip;
  }

  return proxies;
}
