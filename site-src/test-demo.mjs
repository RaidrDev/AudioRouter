// Run with the same local server and Chromium as scripts/browser.mjs:
// node site-src/test-demo.mjs http://localhost:8000
import assert from 'node:assert/strict';
import { withBrowser } from '../scripts/browser.mjs';

await withBrowser(async open => {
  for (const path of ['/', '/es/']) {
    for (const width of [320, 1440]) {
      const mobile = width === 320;
      const { page, evaluate, close } = await open(new URL(path, process.argv[2]).href, {
        width, height: mobile ? 640 : 900, mobile,
        media: mobile ? [{ name: 'prefers-reduced-motion', value: 'reduce' }] : [],
      });
      const press = async (key, code, windowsVirtualKeyCode) => {
        for (const type of ['keyDown', 'keyUp']) {
          await page('Input.dispatchKeyEvent', { type, key, code, windowsVirtualKeyCode });
        }
      };
      for (let i = 0; i < 15 && !await evaluate('document.activeElement.matches(".key input")'); i++) {
        await press('Tab', 'Tab', 9);
      }
      assert(await evaluate('document.activeElement.matches(".key input:focus-visible")'));
      for (const [step, swapped] of [false, true, false].entries()) {
        if (step) await press(' ', 'Space', 32);
        const state = await evaluate(`(async () => {
          const el = selector => document.querySelector(selector);
          const animations = document.getAnimations();
          await Promise.all(animations.map(a => a.finished));
          return {
            checked: document.activeElement.checked,
            crossed: el('.cross').getBoundingClientRect().height > 0,
            musicOnSpeakers: getComputedStyle(el('.music')).color === getComputedStyle(el('.speakers')).color,
            description: el('#routing').innerText.trim(),
            animations: animations.length,
          };
        })()`);
        assert.equal(state.checked, swapped);
        assert.equal(state.crossed, !swapped);
        assert.equal(state.musicOnSpeakers, swapped);
        if (mobile) assert.equal(state.animations, 0);
        const tree = await page('Accessibility.getFullAXTree');
        const control = tree.nodes.find(n => n.role.value === 'checkbox');
        assert(control.name.value && state.description.includes('Safari'));
        assert.equal(control.description.value, state.description);
      }
      await press('Tab', 'Tab', 9);
      assert(await evaluate('document.activeElement.matches(".tour summary")'));
      await press(' ', 'Space', 32);
      assert(await evaluate('document.activeElement.parentElement.open'));
      await close();
      console.log('ok', path, width);
    }
  }
});
