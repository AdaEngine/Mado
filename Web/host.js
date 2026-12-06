import { ConsoleStdout, File, OpenFile, WASI } from "@bjorn3/browser_wasi_shim";
import { createMadoHost } from "./runtime.js";

/** Starts a standalone Mado executable in the supplied element. */
export async function startMado({ wasm, mount, stdout = console.log, stderr = console.error }) {
  const host = createMadoHost({ mount, stderr });
  const wasi = new WASI([], [], [
    new OpenFile(new File([])), ConsoleStdout.lineBuffered(stdout), ConsoleStdout.lineBuffered(stderr),
  ]);
  const response = await fetch(wasm);
  if (!response.ok) throw new Error(`Could not load WebAssembly: ${response.status}`);
  const { instance } = await WebAssembly.instantiate(await response.arrayBuffer(), {
    wasi_snapshot_preview1: wasi.wasiImport,
    mado: host.imports,
  });
  host.bind(instance);
  wasi.initialize(instance);
  instance.exports.mado_start();
  return { canvas: host.canvas, droppedFiles: host.droppedFiles, requestClose: host.requestClose };
}
