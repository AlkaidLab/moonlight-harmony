// Load production ArkTS service classes in Node without device-only imports.
// Node 22+ supplies type stripping; older local Node versions can use the
// TypeScript compiler already bundled with DevEco, or TYPESCRIPT_PATH.
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { stripTypeScriptTypes } = require('node:module');

/**
 * strip-only 模式不支持 enum（会生成运行时代码）。
 * 测试只需读取枚举值，这里把显式赋值的字符串/数字枚举转成等价的常量对象。
 */
function enumsToObjects(source) {
  return source.replace(/^([ \t]*)(?:export\s+)?enum\s+(\w+)\s*\{([\s\S]*?)\}/gm,
    (match, indent, name, body) => {
      // Ignore trailing comments before splitting enum members (e.g. audio channel masks).
      const members = body.replace(/(^|\s)\/\/.*$/gm, '$1').split(',').map(entry => entry.trim()).filter(Boolean);
      const properties = members.map(entry => {
        const parts = entry.split('=');
        if (parts.length < 2) {
          throw new Error(`load-arkts: 枚举 ${name} 的成员 ${entry} 缺少显式初始值`);
        }
        return `${parts[0].trim()}: ${parts.slice(1).join('=').trim()}`;
      });
      return `${indent}const ${name} = { ${properties.join(', ')} };`;
    });
}

function stripTypes(source) {
  if (typeof stripTypeScriptTypes === 'function') {
    return stripTypeScriptTypes(source);
  }
  const candidates = [
    process.env.TYPESCRIPT_PATH,
    'typescript',
    process.env.DEVECO_HOME && path.join(process.env.DEVECO_HOME,
      'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'),
    process.env.DEVECO_HOME && path.join(process.env.DEVECO_HOME,
      'Contents/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'),
    '/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript',
    '/Applications/DevEco Studio.app/Contents/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'
  ].filter(Boolean);
  for (const candidate of candidates) {
    let compiler;
    try {
      compiler = require(candidate);
    } catch (error) {
      if (error.code === 'MODULE_NOT_FOUND') continue;
      throw error;
    }
    return compiler.transpileModule(source, {
      compilerOptions: {
        target: compiler.ScriptTarget.ES2020,
        module: compiler.ModuleKind.CommonJS
      }
    }).outputText;
  }
  throw new Error('Use Node 22.13+ or set TYPESCRIPT_PATH to a TypeScript compiler.');
}

/** 文案取中文资源，与 common/Str.ets 的取值方式一致，便于测试断言界面文字 */
let localizedStrings;
const Str = {
  get(name, ...args) {
    if (!localizedStrings) {
      const dir = path.resolve(__dirname, '../../entry/src/main/resources/zh_CN/element');
      localizedStrings = new Map(fs.readdirSync(dir).flatMap(file =>
        JSON.parse(fs.readFileSync(path.join(dir, file), 'utf8')).string ?? [])
        .map(item => [item.name, item.value]));
    }
    const text = localizedStrings.get(name);
    if (text === undefined) throw new Error(`load-arkts: unknown string ${name}`);
    if (args.length === 0) return text;
    return text.replace(/%%|%(\d)\$s/g, (match, index) => index ? String(args[index - 1] ?? '') : '%');
  }
};

function loadArkTsModule(relativePath, bindings, exportNames) {
  const filename = path.resolve(__dirname, '../..', relativePath);
  const source = enumsToObjects(fs.readFileSync(filename, 'utf8')
    // Load plain data builders before the ArkUI component DSL.
    .split(/^@Component(?:V2)?\s*$/m)[0]
    .replace(/^import\s[\s\S]*?;\s*$/gm, '')
    // OHOS 编译期注解无运行时语义，装饰器也无法被类型擦除
    .replace(/^\s*@SuppressWarnings\(.*\)\s*$/gm, '')
    .replace(/^\s*@Observed\s*$/gm, '')
    .replace(/^export\s+(?=(?:class|interface|const|(?:async\s+)?function|type|enum)\s)/gm, ''));
  const context = vm.createContext({
    Str, $r: name => name.replace('app.string.', ''),
    Error, console, setTimeout, clearTimeout, setInterval, clearInterval,
    ...bindings
  });
  vm.runInContext(stripTypes(source) +
    '\nglobalThis.__arktsExports = { ' + exportNames.join(', ') + ' };', context, { filename });
  return context.__arktsExports;
}

module.exports = { loadArkTsModule, stripTypes, Str };
