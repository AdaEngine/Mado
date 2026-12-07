import assert from "node:assert/strict";
import test from "node:test";
import { createMadoHost } from "../runtime.js";

class Element extends EventTarget {
  constructor() {
    super();
    this.style = {};
    this.dataset = {};
    this.children = [];
  }

  setAttribute() {}
  append(...children) {
    for (const child of children) {
      child.parentNode = this;
      this.children.push(child);
    }
  }
  contains(child) { return this.children.includes(child); }
  getBoundingClientRect() { return { left: 0, top: 0, width: 240, height: 160 }; }
}

function installDOM(t) {
  const frames = new Map();
  const mutations = [];
  let nextFrame = 0;
  const globals = {
    document: Object.assign(new EventTarget(), { createElement: () => new Element() }),
    window: new EventTarget(),
    devicePixelRatio: 2,
    ResizeObserver: class { observe() {} },
    MutationObserver: class {
      constructor(callback) { mutations.push(callback); }
      observe() {}
    },
    requestAnimationFrame: callback => {
      frames.set(++nextFrame, callback);
      return nextFrame;
    },
    cancelAnimationFrame: id => frames.delete(id),
  };
  for (const [name, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { value, configurable: true });
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, name, previous);
      else delete globalThis[name];
    });
  }
  return { frames, mutations };
}

test("the host delivers every scheduled redraw in a single guest step", t => {
  const { frames } = installDOM(t);
  const mount = new Element();
  const host = createMadoHost({ mount, fillMount: true });
  const redraws = [];
  let steps = 0;
  host.bind({
    exports: {
      mado_event: (id, kind) => {
        if (kind === 5) redraws.push(id);
        host.imports.schedule(0);
      },
      mado_step: () => {
        steps += 1;
        host.imports.schedule(-1);
      },
    },
  });

  host.imports.create(1, 200, 150, 1, 0, 0);
  host.imports.create(2, 200, 150, 1, 0, 0);
  host.imports.command(1, 10, 0, 0);
  assert.equal(host.canvas(1), mount.children[0].children[0]);
  assert.equal(host.canvas(1).width, 480);
  assert.equal(frames.size, 1);

  const [id, callback] = frames.entries().next().value;
  frames.delete(id);
  callback();
  assert.deepEqual(redraws, [1, 2]);
  assert.equal(steps, 1);
  assert.equal(frames.size, 0);
});

test("native paste delivers text once from the active editor", t => {
  installDOM(t);
  const host = createMadoHost({ mount: new Element() });
  const memory = new WebAssembly.Memory({ initial: 1 });
  const commits = [];
  host.bind({ exports: {
    memory,
    mado_event() {},
    mado_alloc: () => 1,
    mado_free() {},
    mado_text_event: (id, kind, pointer, length) => {
      commits.push([id, kind, new TextDecoder().decode(new Uint8Array(memory.buffer, pointer, length))]);
    },
  } });
  host.imports.create(7, 240, 160, 1, 0, 0);
  host.imports.command(7, 14, 1, 0);
  const editor = host.canvas(7).parentNode.children[1];
  const paste = new Event("paste", { cancelable: true });
  paste.clipboardData = { getData: () => "Пример 🐈" };
  editor.dispatchEvent(paste);
  const beforeInput = new Event("beforeinput");
  beforeInput.inputType = "insertFromPaste";
  editor.dispatchEvent(beforeInput);
  assert.equal(paste.defaultPrevented, true);
  assert.deepEqual(commits, [[7, 0, "Пример 🐈"]]);
});

test("physical key input preserves the Caps Lock modifier", t => {
  installDOM(t);
  const host = createMadoHost({ mount: new Element() });
  const modifiers = [];
  host.bind({ exports: {
    memory: new WebAssembly.Memory({ initial: 1 }),
    mado_event() {},
    mado_alloc: () => 1,
    mado_free() {},
    mado_key: (_id, _code, _flags, mods) => modifiers.push(mods),
  } });
  host.imports.create(7, 240, 160, 1, 0, 0);
  for (const locked of [true, false]) {
    const key = new Event("keydown");
    Object.assign(key, { key: locked ? "A" : "a", code: "KeyA", keyCode: 65,
      getModifierState: modifier => modifier === "CapsLock" && locked });
    host.canvas(7).dispatchEvent(key);
  }
  assert.deepEqual(modifiers, [16, 0]);
});

test("removing a mounted canvas reports detachment once and cancels redraws", t => {
  const { mutations, frames } = installDOM(t);
  const host = createMadoHost({ mount: new Element() });
  const events = [];
  host.bind({ exports: { mado_event: (id, kind) => events.push([id, kind]), mado_step() {} } });
  host.imports.create(7, 240, 160, 1, 0, 0);
  const canvas = host.canvas(7);
  canvas.isConnected = false;
  canvas.parentNode = null;
  mutations[0]();
  mutations[0]();
  host.imports.command(7, 10, 0, 0);
  const [id, callback] = frames.entries().next().value;
  frames.delete(id);
  callback();
  assert.deepEqual(events, [[7, 1], [7, 15]]);
  assert.equal(frames.size, 0);
});

test("a root can remount the same canvas after a suspended frame", t => {
  const { mutations } = installDOM(t);
  let mount = new Element();
  const host = createMadoHost({ mount: () => mount });
  const occlusions = [];
  host.bind({ exports: {
    mado_event: (_id, kind, value) => { if (kind === 16) occlusions.push(value); },
    mado_step() {},
  } });
  host.imports.create(7, 240, 160, 1, 0, 0);
  const canvas = host.canvas(7);
  const frame = canvas.parentNode;
  canvas.isConnected = false;
  mount = undefined;
  mutations[0]();
  mutations[0]();
  assert.deepEqual(occlusions, [1]);

  mount = new Element();
  mount.isConnected = true;
  mutations[0]();
  assert.equal(mount.children[0], frame);
  assert.equal(host.canvas(7), canvas);
  assert.deepEqual(occlusions, [1, 0]);
});
