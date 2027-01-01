import assert from 'node:assert/strict';

export async function testHome(open, base) {
  for (const lang of ['en', 'es']) {
    for (const width of [320, 520, 600, 834, 950, 1440]) {
      const url = new URL(lang === 'es' ? '/es/' : '/', base);
      const { page, evaluate, close } = await open(url.href, {
        width, height: width === 320 ? 640 : 900, mobile: width <= 600,
      });
      const press = async (key, code, windowsVirtualKeyCode) => {
        for (const type of ['keyDown', 'keyUp']) {
          await page('Input.dispatchKeyEvent', { type, key, code, windowsVirtualKeyCode,
            text: type === 'keyDown' && key === 'Enter' ? '\r' : '' });
        }
      };
      const tab = () => press('Tab', 'Tab', 9);
      const hero = await evaluate(`(() => {
        const panel = document.querySelector('.hero img');
        const action = document.querySelector('.hero a');
        return {
          image: new URL(panel.currentSrc).pathname,
          loaded: panel.naturalWidth > 0 && panel.alt.length > 0,
          visible: panel.getBoundingClientRect().top < innerHeight &&
            action.getBoundingClientRect().bottom <= innerHeight,
          download: action.href,
          actions: document.querySelectorAll('.hero :is(a,button,input)').length,
          nav: document.querySelector('.get').offsetWidth > 0,
        };
      })()`);
      assert.equal(hero.image, '/assets/panel-' + lang + '.webp');
      assert(hero.loaded && hero.visible);
      assert.match(hero.download, /\.dmg$/);
      assert.equal(hero.actions, 1);
      if (width >= 834) assert(hero.nav);

      // Check the edges as well as the center. A decorative layer once intercepted
      // only the bottom of the Mac download link on narrow screens.
      const blocked = await evaluate(`(() => {
        const misses = [];
        for (const link of document.querySelectorAll('.site-header a, .hero a')) {
          const box = link.getBoundingClientRect();
          if (!box.width || !box.height) continue;
          for (const x of [.1, .5, .9]) for (const y of [.05, .5, .95]) {
            const hit = document.elementFromPoint(box.left + x * box.width, box.top + y * box.height);
            if (!link.contains(hit)) misses.push([link.textContent.trim(), x, y, hit?.className]);
          }
        }
        return misses;
      })()`);
      assert.deepEqual(blocked, [], `Blocked links at ${lang} ${width}px`);

      const focused = selector => evaluate(`(() => {
        const el = document.activeElement;
        const style = getComputedStyle(el);
        return el.matches('${selector}:focus-visible') && style.outlineStyle !== 'none'
          && parseFloat(style.outlineWidth) >= 2 && style.outlineColor !== 'rgba(0, 0, 0, 0)';
      })()`);
      await tab();
      assert(await focused('.skip-link'));
      await press('Enter', 'Enter', 13);
      assert(await evaluate(`document.activeElement.id === 'main' && location.hash === '#main'
        && getComputedStyle(document.activeElement).outlineStyle === 'none'`));
      await tab();
      assert(await focused('.hero a'));
      const features = await evaluate('document.querySelectorAll(".tour details").length');
      for (let count = 1; count <= features; count++) {
        await tab();
        assert(await focused('.tour summary'));
        await press(' ', 'Space', 32);
        assert.equal(await evaluate('document.querySelectorAll(".tour details[open]").length'), count);
        const hasGuide = await evaluate('!!document.activeElement.closest("details").querySelector("a")');
        if (hasGuide) {
          await tab();
          assert(await focused('.tour details a'));
        }
      }
      await tab();
      assert(await focused('.guides a'));
      assert(await evaluate(`document.activeElement.matches('.guides a:focus-visible') &&
        getComputedStyle(document.activeElement).outlineColor === 'rgb(255, 255, 255)'`));
      await close();
      console.log('ok', lang, width);
    }
  }
}
