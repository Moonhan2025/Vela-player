const ordinalWords = {
  'i': 1,
  'ii': 2,
  'iii': 3,
  'iv': 4,
  'v': 5,
  'vi': 6,
  'vii': 7,
  'viii': 8,
  'ix': 9,
  'x': 10,
  '一': 1,
  '二': 2,
  '三': 3,
  '四': 4,
  '五': 5,
  '六': 6,
  '七': 7,
  '八': 8,
  '九': 9,
  '十': 10,
  '前篇': 1,
  '后篇': 2,
  '後篇': 2,
};

const extraAliases = [
  [
    '葬送的芙莉莲',
    '葬送的芙莉蓮',
    '葬送のフリーレン',
    'Frieren',
    "Frieren: Beyond Journey's End",
    'Sousou no Frieren',
  ],
];

enum Feature { regular, movie, ova, oad, sp, recap, extra }

const featurePatterns = {
  Feature.movie: r'剧场版|劇場版|电影版|\bmovie\b',
  Feature.ova: r'(?<![a-z])ova(?![a-z])',
  Feature.oad: r'(?<![a-z])oad(?![a-z])',
  Feature.sp: r'(?<![a-z])sp(?:ecial)?(?![a-z])|特别篇|特別篇',
  Feature.recap: r'总集篇|總集篇|総集[編编]|\brecap\b',
};
