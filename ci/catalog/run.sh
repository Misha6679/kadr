#!/bin/bash
# Скачивает открытые каталоги (лицензия MIT), переводит шейдеры и компилирует каждый. Итог — report/Catalog.json.
set -uo pipefail
mkdir -p report work/metal
git clone -q --depth 1 https://github.com/gl-transitions/gl-transitions work/gl
git clone -q --depth 1 https://github.com/Vidvox/ISF-Files work/isf
swiftc -O Sources/Shader.swift ci/catalog/main.swift -o work/catalog 2> report/swift.txt || { cat report/swift.txt; exit 1; }
{
  work/catalog work/gl/transitions work/metal gl
  work/catalog work/isf/ISF work/metal isf
} | tee report/translate.txt

METAL=$(xcrun -sdk iphoneos -f metal)
SDK=$(xcrun -sdk iphoneos --show-sdk-path)
compile() {
  perl -e 'alarm 120; exec @ARGV' "$METAL" -std=metal3.0 -target air64-apple-ios17.0 -isysroot "$SDK" -Werror=uninitialized -c "$1" -o /dev/null 2> "${1%.metal}.log" \
    && touch "${1%.metal}.ok"
}
export -f compile; export METAL SDK
ls work/metal/*.metal | xargs -P 6 -I{} bash -c 'compile {}'

python3 - <<'PY'
import collections, json, os, re, subprocess
result, errors, kinds = [], [], collections.Counter()
for prefix, repo, path, ext in [('gl', 'gl-transitions/gl-transitions', 'transitions', 'glsl'), ('isf', 'Vidvox/ISF-Files', 'ISF', 'fs')]:
    commit = subprocess.check_output(['git', '-C', f'work/{prefix}', 'rev-parse', 'HEAD'], text=True).strip()
    for item in json.load(open(f'work/metal/{prefix}.json')):
        base = f"work/metal/{item['id']}"
        if os.path.exists(base + '.ok'):
            result.append({'kind': item['kind'], 'name': item['name'], 'author': item['author'][:80], 'about': item['about'][:220],
                           'tags': item['tags'][:6], 'license': 'MIT', 'source': f'{repo}/{commit}/{path}/{item["name"]}.{ext}'})
        else:
            log = open(base + '.log').read() if os.path.exists(base + '.log') else 'нет вывода'
            lines = re.findall(r'error: .*', log) or [log[:200]]
            kinds[re.sub(r"'[^']*'", "'…'", lines[0])] += 1
            errors.append(f"== {prefix} {item['name']}\n" + '\n'.join(lines[:3]))
json.dump(result, open('report/Catalog.json', 'w'), ensure_ascii=False, separators=(',', ':'))
total = collections.Counter((r['source'].split('/')[1], r['kind']) for r in result)
with open('report/summary.txt', 'w') as f:
    f.write(f'Подошло {len(result)}: {dict(total)}, не собралось {len(errors)}\n\n')
    for text, count in kinds.most_common(40): f.write(f'{count:4} {text}\n')
    f.write('\n' + '\n'.join(errors))
print(open('report/summary.txt').read()[:3000])
PY
