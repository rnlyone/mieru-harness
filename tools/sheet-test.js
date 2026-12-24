// osascript -l JavaScript tools/sheet-test.js   (from the repository root)
// Checks the spreadsheet's formulas, number formats and typing (assets/sheet/calc.js).
ObjC.import('Foundation');
var SRC = ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError('assets/sheet/calc.js', $.NSUTF8StringEncoding, null));
var CHECKS = `
let out = [], S = { names: { Rate: 'Main!$B$1' }, sheets: [] };
const cell = t => typeof t === 'string' && t[0] === '=' ? { v: null, f: t.slice(1), s: 0 } : t == null ? undefined : { v: t, s: 0 };
const sheet = (name, rows) => ({ name, rows: rows.map(w => ({ c: w.map(cell) })) });
const put = (i, r, c, x) => { S.sheets[i].rows[r].c[c] = x; };
const is = (got, want, what) => { const a = JSON.stringify(got), b = JSON.stringify(want); if (a !== b) out.push(what + ': ' + a + ' is not ' + b); n++; };
let n = 0;
S.sheets = [sheet('Main', [['Rate', 0.1], ['Tea', 3, 4], ['Coffee', 5, 6], ['Milk', 2, 1.5], ['tea', 10, null]]), sheet('My Data', [[46000, 'x'], [46031, 'y']])];
const f = (t, at = 9) => { S.sheets[0].rows[at] = { c: [{ v: null, f: t, s: 0 }] }; calculate([], false, put); const v = S.sheets[0].rows[at].c[0].v; S.sheets[0].rows.length = 5; return typeof v === 'number' ? +v.toPrecision(12) : v; };
for (const [t, want] of [
  ['1+2*3^2', 19], ['-2^2', 4], ['(1+2)%', 0.03], ['"a"&1&TRUE', 'a1TRUE'], ['1/0', '#DIV/0!'], ['0.1+0.2=0.3', true], ['"A"="a"', true], ['SUM(B2:B5)', 20], ['SUM(B2:B5,1,"2")', 23], ['AVERAGE(C2:C5)', 3.83333333333], ['COUNT(A1:C5)', 8], ['COUNTA(A1:C5)', 13], ['COUNTBLANK(A1:C5)', 2],
  ['SUMPRODUCT(B2:B5,C2:C5)', 45], ['SUMPRODUCT((B2:B5>2)*C2:C5)', 10], ['SUM(IF(B2:B5>2,B2:B5,0))', 18], ['SUMIF(A2:A5,"tea",B2:B5)', 13], ['SUMIF(B2:B5,">2")', 18], ['COUNTIF(A2:A5,"*e*")', 3], ['COUNTIFS(A2:A5,"tea",B2:B5,">5")', 1], ['AVERAGEIF(A2:A5,"tea",B2:B5)', 6.5], ['MAXIFS(B2:B5,A2:A5,"tea")', 10],
  ['VLOOKUP("coffee",A2:C5,3,FALSE)', 6], ['VLOOKUP("none",A2:C5,3,FALSE)', '#N/A'], ['IFERROR(VLOOKUP("none",A2:C5,3,0),"-")', '-'], ['XLOOKUP("Milk",A2:A5,B2:B5)', 2], ['XLOOKUP("zz",A2:A5,B2:B5,"none")', 'none'], ['INDEX(A2:C5,MATCH("Milk",A2:A5,0),2)', 2], ['SUM(INDEX(A2:C5,0,2))', 20], ['MATCH(4,{1,3,5},1)', 2], ['HLOOKUP(3,{1,3;"a","b"},2,0)', 'b'], ['LOOKUP(4,{1,3,5},{"a","b","c"})', 'b'],
  ['Rate*B2', 0.3], ["COUNT('My Data'!A:A)", 2], ["TEXT('My Data'!A1,\\"d mmm yyyy\\")", '9 Dec 2025'], ['IF(B2>2,"big","small")', 'big'], ['IFS(B2>5,1,B2>2,2)', 2], ['SWITCH(3,1,"a",3,"c","z")', 'c'], ['CHOOSE(2,"a","b")', 'b'], ['AND(B2>1,C2>1)', true], ['NOT(TRUE)', false], ['ISNA(NA())', true], ['ISBLANK(C5)', true],
  ['ROUND(2.345,2)', 2.35], ['ROUND(-2.5,0)', -3], ['ROUNDUP(1234,-2)', 1300], ['ROUNDDOWN(1.29,1)', 1.2], ['MOD(-3,5)', 2], ['INT(-1.5)', -2], ['CEILING(7,5)', 10], ['MEDIAN(1,3,2,10)', 2.5], ['STDEV(1,2,3,4)', 1.29099444874], ['LARGE(B2:B5,2)', 5], ['RANK(5,B2:B5)', 2], ['PERCENTILE(B2:B5,0.5)', 4], ['SUBTOTAL(9,B2:B5)', 20],
  ['LEFT("Mieru",2)&RIGHT("Mieru",2)&MID("Mieru",3,1)', 'Mirue'], ['TEXTJOIN(", ",TRUE,A2:A5)', 'Tea, Coffee, Milk, tea'], ['SUBSTITUTE("a-b-c","-","+",2)', 'a-b+c'], ['TRIM("  a   b ")', 'a b'], ['PROPER("hello world")', 'Hello World'], ['FIND("e","Mieru")', 3], ['SEARCH("R?","mieru")', 4], ['LEN("abc")', 3], ['VALUE("12%")', 0.12], ['REPT("ab",3)', 'ababab'],
  ['DATE(2026,1,31)', 46053], ['EDATE(DATE(2026,1,31),1)-DATE(2026,2,28)', 0], ['EOMONTH(DATE(2026,2,1),0)-DATE(2026,2,28)', 0], ['WEEKDAY(DATE(2026,12,23))', 4], ['WEEKDAY(DATE(2026,12,23),2)', 3], ['WEEKNUM(DATE(2026,12,23))', 52], ['ISOWEEKNUM(DATE(2026,12,23))', 52], ['NETWORKDAYS(DATE(2026,12,21),DATE(2026,12,31))', 9], ['DATEDIF(DATE(2000,5,20),DATE(2026,5,19),"Y")', 25], ['YEAR(DATE(2026,13,1))', 2027], ['HOUR(0.75)', 18], ['DAYS(DATE(2026,3,1),DATE(2026,2,1))', 28],
  ['PMT(0.01,12,1000)', -88.8487886783], ['FV(0.01,12,-100)', 1268.25030132], ['NPV(0.1,100,100)', 173.553719008], ['IRR({-100,60,60})', 0.130662386292], ['MAX(B2:B5)-MIN(B2:B5)', 8], ['UNKNOWNFN(1)', null], ['SUM(Table1[Qty])', null], ['ROW()', 10], ['A9', 0], ['SUM(A1:A3', null],
]) is(f(t), want, t);
is(tree('SUM(A1:A3').bad, true, 'a mistake'); is(tree('SUM(Table1[Qty])').bad, undefined, 'a table reference is no mistake'); is(tree('1+').bad, true, 'half a sum');
// Only what depends on a change is worked out again; unknown functions keep what they had.
S.sheets = [sheet('A', [[1, '=A1+1', '=B1*2', 9], ['=SUM(A1:A1)', null, '=D1']])]; calculate([], false, put); const seen = [];
S.sheets[0].rows[0].c[3].v = 10; calculate([[0, 0, 3]], false, (i, r, c, x) => { seen.push([r, c, x.v]); put(i, r, c, x); }); is(seen, [[1, 2, 10]], 'one change'); is(S.sheets[0].rows[0].c.map(x => x.v), [1, 2, 4, 10], 'values');
S.sheets[0].rows[0].c[1] = { v: 7, f: 'WHATEVER(A1)', s: 0 }; S.sheets[0].rows[0].c[0].v = 5; calculate([[0, 0, 0]], false, put); is([S.sheets[0].rows[0].c[1].v, S.sheets[0].rows[0].c[1].q, S.sheets[0].rows[1].c[0].v], [7, 1, 5], 'unknown keeps its value');
S.sheets = [sheet('A', [['=B1', '=A1']])]; is(calculate([], false, put) != null, true, 'a circle is told'); 
{ const N = 20000, rows = []; for (let r = 0; r < N; r++) rows.push([1, r + 1 < N ? '=A' + (r + 1) + '+B' + (r + 2) : '=A' + (r + 1)]); S.sheets = [sheet('A', rows)]; const t = Date.now(); calculate([], false, put); is(S.sheets[0].rows[0].c[1].v, N, 'a chain that runs upward'); S.sheets[0].rows[N - 1].c[0].v = 2; calculate([[0, N - 1, 0]], false, put); is(S.sheets[0].rows[0].c[1].v, N + 1, 'and again'); if (Date.now() - t > 4000) out.push('slow: ' + (Date.now() - t)); }
is([shift('SUM(A1:A5)+T!B9', 'S', ['r', 'S', 2, 3]), shift('S!B2+B2', 'T', ['r', 'S', 1, -1]), shift("S!A1&\\"S!A1\\"", 'T', ['name', 'S', 'New one']), translate('A1+$A$1+B:B', 1, 1), translate('A1', -1, 0)], ['SUM(A1:A8)+T!B9', '#REF!+B2', "'New one'!A1&\\"S!A1\\"", 'B2+$A$1+C:C', '#REF!'], 'references');
// A bad length or start is an error, and SUBTOTAL 1-11 counts rows hidden by hand.
S.sheets = [sheet('A', [[1], [2], [3]])]; { const g = (t, at = 6) => { S.sheets[0].rows[at] = { c: [{ v: null, f: t, s: 0 }] }; calculate([], false, put); const v = S.sheets[0].rows[at].c[0].v; return v; };
  is(['LEFT("abc",-1)', 'RIGHT("abc",-1)', 'MID("abc",0,2)', 'MID("abc",2,-1)', 'LEFT("abc",0)', 'MID("abc",2,9)'].map(t => g(t)).map(String), ['#VALUE!', '#VALUE!', '#VALUE!', '#VALUE!', '', 'bc'], 'text lengths');
  S.sheets[0].rows[1].hid = true; is([g('SUBTOTAL(9,A1:A3)'), g('SUBTOTAL(109,A1:A3)')], [6, 4], 'hidden by hand');
  S.sheets[0].filter = { box: [0, 0, 2, 0], cols: { 0: ['1', '3'] } }; is([g('SUBTOTAL(9,A1:A3)'), g('SUBTOTAL(109,A1:A3)')], [4, 4], 'hidden by a filter'); delete S.sheets[0].filter; }
S.d1904 = false;
for (const [v, c, want] of [
  [1234.5, '#,##0.00', '1,234.50'], [-1234.5, '#,##0.00', '-1,234.50'], [-5, '#,##0;(#,##0)', '(5)'], [0, '0;-0;"zero"', 'zero'], [1250000, '"Rp "#,##0', 'Rp 1,250,000'], [1250000, '[$Rp-421]#,##0', 'Rp1,250,000'], [0.256, '0.0%', '25.6%'], [12345678, '#,##0.0,,"M"', '12.3M'], [5, '000', '005'], [0.5, '#.##', '.5'], [3, '0.##', '3'], [1234567, '000-0000', '123-4567'], [12345, '0.00E+00', '1.23E+04'], [0.00012, '0.0E+0', '1.2E-4'], [1.75, '# ?/?', '1 3/4'], [0.5, '# ?/?', '1/2'],
  [46379.5729166667, 'dd/mm/yyyy hh:mm', '23/12/2026 13:45'], [46379, 'dddd, d mmmm yyyy', 'Wednesday, 23 December 2026'], [0.0625, 'h:mm AM/PM', '1:30 AM'], [1.5, '[h]:mm', '36:00'], [0.0104, 'mm:ss', '14:59'], ['hi', '@', 'hi'], ['hi', '0;0;0;"<"@">"', '<hi>'], [5, '@', '5'], [-0.001, '0.00', '0.00'], [1e15, 'General', '1E+15'], [0.1 + 0.2, null, '0.3'], [1234567.891, null, '1234567.891'], [150, '[>100]"high";"low"', 'high'], [-44, '_($* #,##0.00_);_($* (#,##0.00)', ' $(44.00'.slice(0, 2) + '(44.00)'],
]) is(shown(v, c), want, c + ' of ' + v);
is(format(-5, '0;[Red]0'), ['5', 'FF0000'], 'red');
for (const [t, v, nf] of [['12%', 0.12, '0%'], ['1,234.50', 1234.5, '#,##0.00'], ['$5', 5, '"$"#,##0'], ['Rp 1,500', 1500, '"Rp "#,##0'], ['(5)', -5], ['1.5', 1.5], ['-3', -3], ['007', '007'], ['+6281234567', '+6281234567'], ['3201234567890123', '3201234567890123'], ['1e3', 1000, '0.00E+00'], ['23/12/2026', 46379, 'dd/mm/yyyy'], ['2026-12-23', 46379, 'yyyy-mm-dd'], ['23 Des 2026', 46379, 'd mmm yyyy'], ['31/02/2026', '31/02/2026'], ['1:30 pm', 0.5625, 'h:mm AM/PM'], ['2026-12-23 12:00', 46379.5, 'yyyy-mm-dd hh:mm'], ['true', true], ['abc', 'abc'], ['1,2,3', '1,2,3'], ['12-B', '12-B']]) { const g = guess(t); is([g.v, g.nf || null], [v, nf || null], 'typed ' + t); }
DEC = ','; is([guess('1.234,5').v, guess('1.500').v, guess('1.5').v, guess('0,25').v, shown(1234.5, '#,##0.00'), shown(1.5, null), toUS('SUM(A1;1,5)&"a;b"')], [1234.5, 1500, 1.5, 0.25, '1.234,50', '1,5', 'SUM(A1,1.5)&"a;b"'], 'comma for decimals');
return (out.length ? 'FAIL\\n' + out.join('\\n') : 'ok') + ' (' + n + ' checks)';
`;
new Function(SRC + CHECKS)();
