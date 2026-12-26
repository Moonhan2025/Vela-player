// Offsets point into the original selector. Only complete attribute comparisons
// in predicate expression positions are candidates for rewriting.
const axes = new Set(('child descendant descendant-or-self parent ancestor ancestor-or-self self ' +
  'following-sibling preceding-sibling attribute following preceding').split(' '));
const arity = new Map();
for (const [names, min, max = min] of [
  ['last position true false text node', 0],
  ['string string-length normalize-space name local-name number', 0, 1],
  ['not boolean count floor ceiling round', 1],
  ['contains starts-with ends-with substring-before substring-after', 2],
  ['translate', 3], ['substring', 2, 3], ['concat', 2, Infinity],
]) for (const name of names.split(' ')) arity.set(name, [min, max]);

const levels = new Map(['|', 'or', 'and', '= != < > <= >= *= ^= ~= $=', '+ -', '* div mod']
  .flatMap((group, i) => group.split(' ').map(op => [op, i + 1])));
const fail = (code = 'unsupported_selector') => { throw new SyntaxError(code); };

function tokenize(source) {
  if (typeof source !== 'string') fail();
  if (source.length > 2048) fail('selector_budget_exceeded');
  const tokens = [];
  const pattern = /\s+|'[^']*'|"[^"]*"|[A-Za-z_][\w.-]*(?::[A-Za-z_][\w.-]*)?|\d+(?:\.\d*)?|\/\/|::|\.\.|[!<>*~^$]=|[/@()[\],|+*.=<>-]/y;
  for (let i = 0; i < source.length;) {
    const match = pattern.exec(source);
    if (!match) fail();
    const raw = match[0];
    if (!/^\s/.test(raw)) tokens.push({ raw, start: i, end: pattern.lastIndex });
    i = pattern.lastIndex;
  }
  return tokens;
}

// As in XPathExpression._xpathCompare, arrays contain the string values
// of all selected nodes. Missing nodes and empty needles never match.
export function matchesSuffix(left, right) {
  const values = item => Array.isArray(item) ? item : [item];
  return values(left).some(value => values(right).some(needle =>
    String(needle ?? '') !== '' && String(value ?? '').endsWith(String(needle))));
}

function parse(source) {
  const tokens = tokenize(source);
  let i = 0, steps = 0, nodes = 0, depth = 0, predicates = 0;
  const css = [];
  const next = () => tokens[i]?.raw;
  const take = value => next() === value && !!tokens[i++];
  const require = value => { if (!take(value)) fail(); };
  const node = () => { if (++nodes > 512) fail('selector_budget_exceeded'); };
  function nested() {
    if (++depth > 32) fail('selector_depth_exceeded');
    expression(1);
    depth--;
  }
  function filters() {
    while (take('[')) {
      predicates++;
      nested();
      require(']');
      predicates--;
    }
  }
  function name() {
    if (!/^[a-zA-Z_]/.test(next() ?? '')) fail();
    return tokens[i++].raw;
  }
  function slash() {
    if (take('//')) { steps++; node(); return true; }
    return take('/');
  }
  function path() {
    do {
      if (++steps > 128) fail('selector_budget_exceeded');
      node();
      if (!take('.') && !take('..')) {
        const attr = take('@');
        if (!attr && tokens[i + 1]?.raw === '::') {
          if (!axes.has(name())) fail();
          require('::');
        }
        if (!take('*')) {
          const test = name();
          if (take('(')) {
            if (attr || !['text', 'node'].includes(test)) fail();
            require(')');
          }
        }
      }
      filters();
    } while (slash());
  }
  function primary() {
    node();
    if (take('-') || take('+')) {
      if (++depth > 32) fail('selector_depth_exceeded');
      primary();
      depth--;
    } else if (/^['"\d]/.test(next() ?? '')) {
      i++;
    } else if (take('(')) {
      nested();
      require(')');
      filters();
      if (slash()) path();
    } else if (tokens[i + 1]?.raw === '(' && !['text', 'node'].includes(next())) {
      const range = arity.get(name());
      if (!range) fail();
      require('(');
      let count = 0;
      if (!take(')')) {
        do { nested(); count++; } while (take(','));
        require(')');
      }
      if (count < range[0] || count > range[1]) fail();
    } else {
      slash();
      path();
    }
  }
  function expression(min) {
    const start = i;
    primary();
    let compared = false;
    while ((levels.get(next()) ?? 0) >= min) {
      const op = next(), level = levels.get(op);
      if (level === 4 && compared) fail();
      compared = level === 4;
      node();
      const leftEnd = i++;
      const right = i;
      expression(level + 1);
      if (op === '$=') {
        // Preserve native comparison: ends-with() uses only the first node
        // and handles an empty needle differently.
        css.push({ op, start: tokens[start].start, end: tokens[i - 1].end });
        continue;
      }
      if (!['*=', '^=', '~='].includes(op)) continue;
      if (!predicates || leftEnd !== start + 2 || tokens[start].raw !== '@' ||
          tokens[start + 1].raw === '*' || i !== right + 1 || !/^['"]/.test(tokens[right].raw)) fail();
      const attr = '@' + tokens[start + 1].raw;
      const literal = tokens[right].raw, q = literal[0], value = literal.slice(1, -1);
      let replacement;
      if (value && op === '*=') replacement = 'contains(' + attr + ', ' + literal + ')';
      if (value && op === '^=') replacement = 'starts-with(' + attr + ', ' + literal + ')';
      if (value && op === '~=' && !/\s/.test(value)) {
        replacement = "contains(concat(' ', normalize-space(" + attr + "), ' '), " + q + ' ' + value + ' ' + q + ')';
      }
      css.push({ op, start: tokens[start].start, end: tokens[right].end, replacement });
    }
  }
  expression(1);
  if (i !== tokens.length) fail();
  return css;
}

export function inspectXPath(source, rewrite = false) {
  try {
    const comparisons = parse(source);
    let output = source;
    if (rewrite) {
      for (const { start, end, replacement } of comparisons.toReversed()) {
        if (replacement) output = output.slice(0, start) + replacement + output.slice(end);
      }
      if (output !== source) parse(output); // Expansion can itself exceed a budget.
    }
    return { output, comparisons };
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
    return { output: source, error: error.message, comparisons: [] };
  }
}
