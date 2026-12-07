// FIWICHAT - un invité (sans l'appli) qui utilise la page dans un vrai navigateur.
// Piloté par tool/sim_network.py : une ligne JSON par ordre sur l'entrée.
//   {"cmd":"open","url":"http://10.10.0.10:8080","name":"Gina"}
//   {"cmd":"people"} {"cmd":"texts","convo":"Salon général"|"Ben"}
//   {"cmd":"send","convo":"...","text":"..."} {"cmd":"reload"} {"cmd":"quit"}
const { chromium } = require('playwright');
const readline = require('readline');

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', (e) => errors.push(String(e)));
  const out = (m) => process.stdout.write(JSON.stringify(m) + '\n');

  async function openConvo(convo) {
    const sel = convo === 'Salon général'
      ? '#list li[data-id="tous"]'
      : `#list li[data-name^="${convo} #"]`;
    await page.waitForSelector(sel, { timeout: 15000 });
    await page.click(sel);
  }
  async function back() { await page.click('#back'); }

  const rl = readline.createInterface({ input: process.stdin });
  out({ ready: true });
  for await (const line of rl) {
    let c;
    try { c = JSON.parse(line); } catch (e) { continue; }
    try {
      if (c.cmd === 'open') {
        await page.goto(c.url);
        await page.fill('#name', c.name);
        await page.click('#go');
        out({ ok: 'open' });
      } else if (c.cmd === 'reload') {
        await page.reload();
        await page.click('#go'); // le pseudo est déjà rempli
        out({ ok: 'reload' });
      } else if (c.cmd === 'people') {
        const names = await page.$$eval('#list li[data-name]', (ls) =>
          ls.filter((l) => l.dataset.id !== 'tous').map((l) => l.dataset.name.split(' #')[0]));
        out({ ok: 'people', people: names });
      } else if (c.cmd === 'texts') {
        await openConvo(c.convo);
        const msgs = await page.$$eval('#msgs .m', (ms) => ms.map((m) => ({
          mine: m.classList.contains('me'),
          text: Array.from(m.childNodes).filter((n) => n.nodeType === 3).map((n) => n.textContent).join(''),
          meta: (m.querySelector('.time') || {}).textContent || '',
        })));
        await back();
        out({ ok: 'texts', msgs });
      } else if (c.cmd === 'send') {
        await openConvo(c.convo);
        await page.fill('#text', c.text);
        await page.click('#send');
        await back();
        out({ ok: 'send' });
      } else if (c.cmd === 'quit') {
        out({ ok: 'quit', errors });
        break;
      }
    } catch (e) {
      out({ ok: c.cmd, fail: String(e).slice(0, 300) });
    }
  }
  await browser.close();
  process.exit(0);
})();
