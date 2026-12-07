import type { Image } from "../protocol.ts";

const DIRECT_IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);
const EXT_TO_MIME: Record<string, string> = {
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  gif: "image/gif",
  webp: "image/webp",
};
const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
const IMAGE_NAME_RE = /\.(png|jpe?g|gif|webp|tiff?|heic|heif|bmp|avif)$/i;

function inferredType(file: File): string {
  if (file.type) return file.type.toLowerCase();
  const match = /\.([a-z0-9]+)$/i.exec(file.name);
  return match ? (EXT_TO_MIME[match[1].toLowerCase()] ?? "") : "";
}

function isImage(file: File, mime: string) {
  return (mime || file.type || "").toLowerCase().startsWith("image/") || IMAGE_NAME_RE.test(file.name);
}

export function imageFiles(transfer: DataTransfer | null): File[] {
  if (!transfer) return [];
  const files: File[] = [];
  for (const item of transfer.items ?? []) {
    if (item.kind !== "file") continue;
    const file = item.getAsFile();
    if (file && isImage(file, item.type)) files.push(file);
  }
  if (files.length > 0) return files;
  return [...(transfer.files ?? [])].filter((file) => isImage(file, file.type));
}

// A model takes PNG, JPEG, GIF and WebP up to a size limit. Other images
// convert to PNG, then to smaller JPEGs until one fits.
async function prepare(file: File): Promise<Blob> {
  const mime = inferredType(file);
  if (DIRECT_IMAGE_TYPES.has(mime) && file.size <= MAX_IMAGE_BYTES) {
    return file.type ? file : new Blob([file], { type: mime });
  }
  let bitmap: ImageBitmap;
  try {
    bitmap = await createImageBitmap(file);
  } catch {
    return file;
  }
  try {
    const canvas = document.createElement("canvas");
    const context = canvas.getContext("2d");
    if (!context) return file;
    const render = (scale: number, type: string, quality?: number) => {
      canvas.width = Math.max(1, Math.round(bitmap.width * scale));
      canvas.height = Math.max(1, Math.round(bitmap.height * scale));
      context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
      return new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, type, quality));
    };
    const png = await render(1, "image/png");
    if (png && png.size <= MAX_IMAGE_BYTES) return png;
    for (const scale of [1, 0.75, 0.5, 0.35]) {
      const jpeg = await render(scale, "image/jpeg", 0.85);
      if (jpeg && jpeg.size <= MAX_IMAGE_BYTES) return jpeg;
    }
    return file;
  } finally {
    bitmap.close();
  }
}

/** The image in `file`, in base64, ready for a prompt. */
export async function encode(file: File): Promise<Image> {
  const payload = await prepare(file);
  const mediaType = (payload.type || file.type).toLowerCase();
  if (!DIRECT_IMAGE_TYPES.has(mediaType)) throw new Error("unsupported image type");
  if (payload.size > MAX_IMAGE_BYTES) throw new Error("image exceeds 5 MB");
  const bytes = new Uint8Array(await payload.arrayBuffer());
  let binary = "";
  for (let start = 0; start < bytes.length; start += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(start, start + 0x8000));
  }
  return { media_type: mediaType, data: btoa(binary) };
}
