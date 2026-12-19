// 校验多语言资源：base（英文）与 zh_CN（中文）的键、占位符一致，代码引用的键都存在。
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const resources = path.join(root, 'entry/src/main/resources');
const errors = [];

function load(qualifier) {
  const dir = path.join(resources, qualifier, 'element');
  const strings = new Map();
  for (const file of fs.readdirSync(dir).filter(name => name.endsWith('.json'))) {
    const content = JSON.parse(fs.readFileSync(path.join(dir, file), 'utf8'));
    for (const { name, value } of content.string ?? []) {
      if (strings.has(name)) errors.push(`${qualifier}: duplicate string "${name}"`);
      strings.set(name, value);
    }
  }
  return strings;
}

// 应用名是品牌名，英文界面也保持原样
const appName = fs.readFileSync(path.join(root, 'entry/src/main/ets/common/AppBrand.ets'), 'utf8')
  .match(/export const APP_NAME\s*=\s*['"]([^'"]+)['"]/)?.[1] ?? '';
const placeholders = value => [...new Set(value.match(/%\d\$s/g) ?? [])].sort().join();
const base = load('base');
const chinese = load('zh_CN');

for (const name of new Set([...base.keys(), ...chinese.keys()])) {
  if (!base.has(name)) errors.push(`base: missing "${name}"`);
  else if (!chinese.has(name)) errors.push(`zh_CN: missing "${name}"`);
  else {
    if (placeholders(base.get(name)) !== placeholders(chinese.get(name))) {
      errors.push(`placeholders differ for "${name}"`);
    }
    if (/[\u3400-\u9fff]/.test(base.get(name).split(appName).join(''))) errors.push(`base: "${name}" contains Chinese text`);
  }
}

const sources = path.join(root, 'entry/src/main/ets');
for (const entry of fs.readdirSync(sources, { recursive: true })) {
  if (!entry.endsWith('.ets')) continue;
  const source = fs.readFileSync(path.join(sources, entry), 'utf8');
  for (const [, name] of source.matchAll(/\$r\('app\.string\.(\w+)'/g)) {
    if (!base.has(name)) errors.push(`${entry}: unknown string "${name}"`);
  }
  // Str 在 EntryAbility.onCreate 才可用：模块顶层常量和 static 字段的初始化里取不到文案
  let topLevel = '';
  let member = '';
  source.split(/\r?\n/).forEach((line, index) => {
    if (/^[\w@]/.test(line)) { topLevel = line; member = ''; }
    else if (/^ {2}[\w@]/.test(line)) member = line;
    if (!line.includes('Str.get(')) return;
    // 值为箭头函数的常量在调用时才取文案，不受限制
    if (/^(export )?(const|let) (?!.*=> *[\[{(]?$)/.test(topLevel) ||
      /^ {2}((private|public|protected) )?static [^(]*=/.test(member)) {
      errors.push(`${entry}:${index + 1}: Str.get() runs before Str.init()`);
    }
  });
}

if (errors.length > 0) {
  console.error(`i18n checks failed:\n  ${errors.join('\n  ')}`);
  process.exit(1);
}
console.log(`i18n checks passed (${base.size} strings).`);
