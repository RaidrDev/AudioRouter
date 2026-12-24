import assert from 'node:assert/strict';

export async function testHome(open, base) {
  for (const lang of ['en', 'es']) {
    for (const width of [320, 834, 1440]) {
      const url = new URL(lang === 'es' ? '/es/' : '/', base);
      const { page, evaluate, close } = await open(url.href, {
        width, height: width === 320 ? 640 : 900, mobile: width === 320,
      });
      const press = async (key, code, windowsVirtualKeyCode) => {
        for (const type of ['keyDown', 'keyUp']) {
          await page('Input.dispatchKeyEvent', { type, key, code, windowsVirtualKeyCode });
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

      for (let i = 0; i < 12 && !await evaluate('document.activeElement.matches(".hero a")'); i++) await tab();
      assert(await evaluate('document.activeElement.matches(".hero a:focus-visible")'));
      for (let count = 1; count <= 3; count++) {
        await tab();
        assert(await evaluate('!!document.activeElement.querySelector(":scope > h3")'));
        await press(' ', 'Space', 32);
        assert.equal(await evaluate('document.querySelectorAll(".tour details[open]").length'), count);
      }
      await tab();
      assert(await evaluate(`document.activeElement.matches('.guides a:focus-visible') &&
        getComputedStyle(document.activeElement).outlineColor === 'rgb(255, 255, 255)'`));
      await close();
      console.log('ok', lang, width);
    }
  }
}
