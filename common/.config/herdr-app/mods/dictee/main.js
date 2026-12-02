import { View, div, svg } from "gpui-kit";
import { exec, readTextFile, watchFolder, checking, theme, props } from "herdr";

// Le bouton micro de la barre d'onglets : il lance ou coupe la dictée, qui tape
// le texte dans le terminal qui a le focus. Herdr n'a pas accès au micro : tout
// passe par voxtype. Sur Omarchy par omarchy-dictation, qui choisit le moteur et
// sérialise les appels ; ailleurs par voxtype directement. Sans l'un ni
// l'autre, le bouton ne s'affiche pas.
//
// L'état (idle, recording, transcribing) se lit dans le fichier que voxtype
// réécrit à chaque changement, $XDG_RUNTIME_DIR/voxtype/state : on surveille
// son dossier plutôt que d'interroger voxtype en boucle.
//
// Prop `bare` : pas de fond ni de trait sous le bouton, pour une barre qui
// les dessine elle-même (celle de herdr-t3).

export default class Dictee extends View {
  init(_props, cx) {
    this.bare = !!props()?.bare;
    this.cmd = null;
    this.state = "idle";
    if (checking()) return;
    cx.spawn(async (cx) => {
      const found = await exec("sh", ["-c", 'command -v omarchy-dictation || command -v voxtype; printf "%s" "$XDG_RUNTIME_DIR"']);
      const [cmd, runtime] = found.stdout.split("\n");
      if (!cmd) return;
      this.cmd = cmd.endsWith("omarchy-dictation") ? [cmd, ["toggle"]] : [cmd, ["record", "toggle"]];
      this.dir = `${runtime}/voxtype`;
      await this.read();
      cx.notify();
      for (;;) {
        try {
          await watchFolder(this.dir);
        } catch {
          // Dossier absent (démon arrêté) ou surveillance refusée : on repasse
          // dans un moment au lieu de tourner à vide.
          await cx.sleep(5000);
        }
        await this.read();
        cx.notify();
      }
    });
  }

  async read() {
    const s = await readTextFile(`${this.dir}/state`).catch(() => null);
    this.state = (s ?? "idle").trim();
  }

  render() {
    const t = theme();
    const bar = div().size_full().flex().items_center().justify_center()
      .when(!this.bare, (el) => el.bg(t.chrome).border_b(1).border_color(t.border));
    if (!this.cmd) return bar;
    const recording = this.state === "recording";
    const busy = this.state === "transcribing";
    const icon = busy
      ? svg("mods/workspace-chrome/spinner.svg").size(14).text_color(t.working).spin(900)
      : svg("mods/dictee/mic.svg").size(15).text_color(recording ? t.blocked : t.muted)
        .when(recording, (el) => el.loop("opacity", { from: 0.35, to: 1, period: 1100 }));
    return bar.child(div().id("dictee").size(28).flex().items_center().justify_center().rounded(7)
      .bg(recording ? t.selected : t.chrome).hover((s) => s.bg(t.hover))
      .tooltip(recording ? "Arrêter la dictée" : busy ? "Transcription…" : "Dicter")
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_click((_e, cx) => cx.spawn(async () => { await exec(this.cmd[0], this.cmd[1]).catch(() => null); }))
      .child(icon));
  }
}
