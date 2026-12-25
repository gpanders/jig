let context: CanvasRenderingContext2D | null = null;

/** Whether the device has the font `name`. Compares text widths, because a browser does not list its fonts. */
export function hasFont(name: string): boolean {
  if (name === "system") return true;
  context ??= document.createElement("canvas").getContext("2d");
  if (!context) return true;
  const width = (family: string) => {
    context!.font = `72px ${family}`;
    return context!.measureText("mmmmWWWWllliii@0Oo").width;
  };
  return ["monospace", "serif", "sans-serif"].some((other) => width(`"${name}", ${other}`) !== width(other));
}
