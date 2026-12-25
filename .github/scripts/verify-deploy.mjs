import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const rootDir = process.cwd();
const errors = [];

const ALLOWED_ROOT_FILES = new Set([
  '.gitignore',
  'CHANGELOG.md',
  'LICENSE',
  'README.md',
  'backup.sh',
  'initialize.sh',
  'load.sh',
  'release.sh',
  'reset.sh',
  'restore.sh',
  'start.sh',
  'stop.sh',
  'uninitialize.sh',
]);

const ALLOWED_ROOT_DIRS = new Set(['.git', '.github', 'apps', 'docs', 'scripts', 'services']);

const EXPECTED_RUNTIME_SCRIPTS = new Set([
  'application-config-preflight.py',
  'application-runtime-layout.sh',
  'deployment-domain.sh',
  'deployment-health.sh',
  'deployment-legal.sh',
  'deployment-mode.sh',
  'deployment-oem.sh',
  'deployment-preflight.sh',
  'deployment-python.sh',
  'deployment-tls.sh',
  'deployment_toml.py',
  'foundation-database.sh',
  'foundation_storage.py',
  'image-refresh.sh',
  'lifecycle-lock.sh',
  'log-retention.sh',
  'native-runtime-refresh.py',
  'native-runtime-start.sh',
  'native-runtime-stop.sh',
  'platform-snapshot.py',
  'reload-traefik-tls.sh',
  'requirements.txt',
  'runtime-instance.sh',
  'runtime-traefik.sh',
  'runtime-validation.sh',
]);

const FORBIDDEN_GLOBAL_PATTERNS = [
  { label: '本机路径 /home/', pattern: /\/home\/[a-z0-9_-]+/i },
  { label: '本机路径 /Users/', pattern: /\/Users\/[a-z0-9_-]+/i },
  { label: '内部路径 ~/codespace', pattern: /~\/codespace/i },
  { label: '内部路径 ~/dataspace', pattern: /~\/dataspace/i },
  { label: '内部测试仓引用 magicTest', pattern: /\bmagicTest\b/i },
  { label: '内部工作区标识 WS-2026', pattern: /WS-2026/ },
  { label: '内部任务标识 TSK-', pattern: /\bTSK-[A-Z0-9]+\b/ },
  { label: '内部评审标识 RCY-', pattern: /\bRCY-[A-Z0-9]+\b/ },
  { label: '内部子域名 mulife.vip', pattern: /(?:default|test|apm)\.mulife\.vip/i },
  { label: '敏感弱口令片段', pattern: /yuxiang/i },
  { label: '私钥材料', pattern: /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/ },
];

const FORBIDDEN_DOC_PATTERNS = [
  {
    label: '内部仓库名',
    pattern:
      /\b(?:magicPlatform|magicRunner|magicBase|magicCas|magicFile|magicWebPortal|magicOrm|magicCommon|magicEngine|magicModulesRepo)\b/,
  },
  { label: '开发模式开关', pattern: /MAGIC_DEPLOYMENT_MODE/ },
  { label: '开发更新入口', pattern: /\bupdate\.sh\b/ },
  { label: '内部开发域名 local.vpc', pattern: /local\.vpc/i },
];

const SECRET_KEYS = new Set(['password', 'clientsecret', 'privatekey', 'accesstoken', 'refreshtoken']);

function hasCommand(cmd) {
  try {
    execFileSync('which', [cmd], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

function walk(dirPath, relPrefix = '') {
  const results = [];
  for (const entry of fs.readdirSync(dirPath, { withFileTypes: true })) {
    if (entry.name === '.git') continue;
    const rel = relPrefix ? `${relPrefix}/${entry.name}` : entry.name;
    const full = path.join(dirPath, entry.name);
    if (entry.isSymbolicLink()) {
      errors.push(`禁止符号链接: ${rel}`);
      continue;
    }
    if (entry.name === 'AGENTS.md') {
      errors.push(`对外发布仓禁止包含 AGENTS.md: ${rel}`);
    }
    if (entry.name === '__pycache__' || /\.(pyc|pyo|tmp|bak|log)$/i.test(entry.name)) {
      errors.push(`禁止临时或缓存文件: ${rel}`);
    }
    if (entry.isDirectory()) {
      results.push(...walk(full, rel));
    } else if (entry.isFile()) {
      results.push({ rel, full });
    }
  }
  return results;
}

// 1. 根入口与目录白名单
for (const entry of fs.readdirSync(rootDir, { withFileTypes: true })) {
  if (entry.isDirectory()) {
    if (!ALLOWED_ROOT_DIRS.has(entry.name)) {
      errors.push(`未登记的根目录: ${entry.name}`);
    }
  } else if (entry.isFile()) {
    if (!ALLOWED_ROOT_FILES.has(entry.name)) {
      errors.push(`未登记的根文件: ${entry.name}`);
    }
  } else if (entry.isSymbolicLink()) {
    errors.push(`根目录禁止符号链接: ${entry.name}`);
  }
}

// 2. scripts/ 严格限制为 25 个运行期辅助脚本
const scriptsDir = path.join(rootDir, 'scripts');
if (!fs.existsSync(scriptsDir) || !fs.statSync(scriptsDir).isDirectory()) {
  errors.push('缺少 scripts/ 目录');
} else {
  const actualScripts = new Set(fs.readdirSync(scriptsDir));
  for (const name of EXPECTED_RUNTIME_SCRIPTS) {
    if (!actualScripts.has(name)) errors.push(`scripts/ 缺少运行期脚本: ${name}`);
  }
  for (const name of actualScripts) {
    if (!EXPECTED_RUNTIME_SCRIPTS.has(name)) errors.push(`scripts/ 包含非允许脚本: ${name}`);
  }
}

// 3. apps/ 禁止出现 apps/models
if (fs.existsSync(path.join(rootDir, 'apps/models'))) {
  errors.push('对外发布仓禁止包含 apps/models/');
}

const files = walk(rootDir);
const bashAvailable = hasCommand('bash');
const pyAvailable = hasCommand('python3');
let jsonCount = 0;
let shCount = 0;
let pyCount = 0;
let mdLinks = 0;

function checkJsonSecrets(val, rel) {
  if (Array.isArray(val)) {
    for (const item of val) checkJsonSecrets(item, rel);
  } else if (val && typeof val === 'object') {
    for (const [k, v] of Object.entries(val)) {
      if (SECRET_KEYS.has(k.toLowerCase()) && v) {
        errors.push(`静态配置包含非空敏感字段 ${k}: ${rel}`);
      }
      checkJsonSecrets(v, rel);
    }
  }
}

const verifySelf = path.join(rootDir, '.github/scripts/verify-deploy.mjs');
const scanExts = /\.(md|sh|py|mjs|js|yml|yaml|json|toml|example)$/i;

for (const { rel, full } of files) {
  if (rel.endsWith('.sh')) {
    shCount++;
    if (bashAvailable) {
      try {
        execFileSync('bash', ['-n', full], { stdio: 'pipe' });
      } catch (err) {
        errors.push(`Shell 语法检查失败: ${rel} (${err.stderr?.toString() || err.message})`);
      }
    }
  } else if (rel.endsWith('.py')) {
    pyCount++;
    if (pyAvailable) {
      try {
        execFileSync(
          'python3',
          [
            '-B',
            '-c',
            'import pathlib, sys; compile(pathlib.Path(sys.argv[1]).read_bytes(), sys.argv[1], "exec")',
            full,
          ],
          {
            stdio: 'pipe',
            env: { ...process.env, PYTHONDONTWRITEBYTECODE: '1' },
          },
        );
      } catch (err) {
        errors.push(`Python 语法检查失败: ${rel} (${err.stderr?.toString() || err.message})`);
      }
    }
  } else if (rel.endsWith('.json')) {
    jsonCount++;
    try {
      const parsed = JSON.parse(fs.readFileSync(full, 'utf8'));
      if (rel.startsWith('services/config/') || rel.startsWith('services/platform/')) {
        checkJsonSecrets(parsed, rel);
      }
    } catch (err) {
      errors.push(`JSON 解析失败: ${rel} (${err.message})`);
    }
  }

  if (rel.endsWith('.env.example')) {
    const lines = fs.readFileSync(full, 'utf8').split(/\r?\n/);
    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith('#') || !trimmed.includes('=')) continue;
      const idx = trimmed.indexOf('=');
      const key = trimmed.slice(0, idx);
      const value = trimmed.slice(idx + 1);
      if (/(PASSWORD|TOKEN|PRIVATE_KEY|CLIENT_SECRET)/i.test(key) && value !== '' && value !== 'CHANGE_ME') {
        errors.push(`环境模板包含非空秘密值 ${key}: ${rel}`);
      }
    }
  }

  // Markdown 相对链接校验
  if (rel.endsWith('.md')) {
    const text = fs.readFileSync(full, 'utf8');
    const linkRe = /\]\(([^)]+)\)/g;
    let m;
    while ((m = linkRe.exec(text)) !== null) {
      const raw = m[1].trim();
      if (/^(https?:|mailto:|#)/i.test(raw)) continue;
      const targetRel = raw.split('#')[0].split('?')[0];
      if (!targetRel) continue;
      mdLinks++;
      const resolved = path.resolve(path.dirname(full), targetRel);
      if (!resolved.startsWith(rootDir + path.sep) && resolved !== rootDir) {
        errors.push(`Markdown 链接越出仓库根: ${rel} -> ${raw}`);
      } else if (!fs.existsSync(resolved)) {
        errors.push(`Markdown 断链: ${rel} -> ${raw}`);
      }
    }
  }

  // release.sh 不得引用 update.sh / update-operation.py
  if (rel === 'release.sh') {
    const text = fs.readFileSync(full, 'utf8');
    if (text.includes('update.sh') || text.includes('update-operation.py')) {
      errors.push('release.sh 不得包含 update.sh 或 update-operation.py');
    }
  }

  // 公开合规与泄露扫描
  if (full !== verifySelf && (scanExts.test(rel) || rel.endsWith('/.env.example'))) {
    const lines = fs.readFileSync(full, 'utf8').split(/\r?\n/);
    const isPublicDoc =
      rel === 'README.md' || rel === 'CHANGELOG.md' || rel === 'apps/README.md' || rel.startsWith('docs/');
    lines.forEach((line, idx) => {
      for (const rule of FORBIDDEN_GLOBAL_PATTERNS) {
        if (rule.pattern.test(line)) {
          errors.push(`${rel}:${idx + 1} 命中禁止项 [${rule.label}] -> ${line.trim()}`);
        }
      }
      if (isPublicDoc) {
        for (const rule of FORBIDDEN_DOC_PATTERNS) {
          if (rule.pattern.test(line)) {
            errors.push(`${rel}:${idx + 1} 公开文档命中禁止项 [${rule.label}] -> ${line.trim()}`);
          }
        }
      }
    });
  }
}

if (errors.length > 0) {
  console.error('❌ zhiweave-deploy 校验失败:');
  for (const e of errors.slice(0, 50)) console.error('  -', e);
  if (errors.length > 50) console.error(`  ... 另有 ${errors.length - 50} 项错误`);
  process.exit(1);
}

console.log(
  `✅ zhiweave-deploy 校验通过（sh=${shCount}, py=${pyCount}, json=${jsonCount}, mdLinks=${mdLinks}, bash=${bashAvailable}, python3=${pyAvailable}）。`,
);
