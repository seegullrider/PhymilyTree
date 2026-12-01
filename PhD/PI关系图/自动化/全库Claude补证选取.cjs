const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const { check } = require('./页面人工访问前检查.cjs');

const db = new DatabaseSync(path.join(__dirname, '检索队列.sqlite'), { readOnly: true });
const now = new Date();
const reviewed = new Set();
const retryCounts = new Map();
for (const file of fs.readdirSync(__dirname).filter(name => /^Claude全库回执-[a-f0-9-]+\.json$/i.test(name))) {
  let receipt;
  try {
    receipt = JSON.parse(fs.readFileSync(path.join(__dirname, file), 'utf8'));
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
    process.stderr.write('待核回执 JSON 无法解析：' + file + '\n');
    continue;
  }
  const retriedInReceipt = new Set();
  for (const item of receipt.items ?? []) {
    if (/^[0-9a-f]{8}$/.test(item.record_id) && ['phd', 'postdoc'].includes(item.stage) &&
        ['已确认', '证据不足', '暂不可访问', '已排除'].includes(item.status) &&
        Array.isArray(item.sources) && item.sources.length && item.evidence && item.next) {
      const key = item.record_id + '|' + item.stage;
      if (!item.retry_at || Date.parse(item.retry_at) > +now) reviewed.add(key);
      if (item.retry_at) retriedInReceipt.add(key);
    }
  }
  for (const key of retriedInReceipt) retryCounts.set(key, (retryCounts.get(key) ?? 0) + 1);
}
// Repeatedly inaccessible records require manual review before another automatic attempt.
for (const [key, count] of retryCounts) if (count >= 3) reviewed.add(key);

const candidates = db.prepare(`
  WITH ranked AS (
    SELECT record_id, recorded_at, details_json,
      row_number() OVER (PARTITION BY record_id ORDER BY recorded_at DESC, rowid DESC) AS rank
    FROM manual_audit_events
  )
  SELECT r.id, r.name, r.unit, r.filename, a.details_json
  FROM ranked AS a JOIN records AS r ON r.id = a.record_id
  WHERE a.rank = 1 AND (
    json_extract(a.details_json, '$.aspects.phd.status') IN ('unresolved', 'group_or_candidate')
    OR json_extract(a.details_json, '$.aspects.postdoc.status') IN ('unresolved', 'group_or_candidate')
  )
  ORDER BY a.recorded_at, r.id
`).all();
const getPages = db.prepare(`
  SELECT url FROM pages
  WHERE record_id = ? AND state IN ('pending', 'retry') AND attempts < 3
  ORDER BY attempts, url
`);
const batch = [];
const noQueuedSource = [];
for (const rec of candidates) {
  const { aspects, next_step } = JSON.parse(rec.details_json);
  const stage = ['phd', 'postdoc'].find(value =>
    ['unresolved', 'group_or_candidate'].includes(aspects[value]?.status) &&
    !reviewed.has(rec.id + '|' + value));
  if (!stage) continue;
  const urls = getPages.all(rec.id).map(row => row.url).filter(url =>
    !/^https?:\/\/(?:www\.)?(?:linkedin|researchgate|wikipedia)\./i.test(url) &&
    !/[?&](?:x-amz-[\w-]+|signature|access_token|token|expires)=/i.test(url) &&
    check(db, url, now, rec.id).allowed).slice(0, 4);
  const item = {
    record_id: rec.id, name: rec.name, unit: rec.unit, filename: rec.filename, stage,
    previous: aspects[stage].note, next_step, queued_sources: urls
  };
  if (urls.length) batch.push(item);
  else if (noQueuedSource.length < 6) noQueuedSource.push(item);
  if (batch.length === 6) break;
}
db.close();
console.log(JSON.stringify(batch.concat(noQueuedSource).slice(0, 6)));
