import { effectKit } from '@kit.ArkGraphics2D';
import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { Logger } from '../common/Logger';

const WIDTH = 40;
const HEIGHT = 30;
const TAG = 'BoxArtCache';

// Leave a margin around the crop so the blur does not sample transparent
// edges. Cap each axis independently to bound memory and keep the crop valid.
// Extreme aspect ratios may stretch the blurred background only.
export function backdropDecodeSize(width: number, height: number): image.Size {
  const scale = Math.max(48 / width, 36 / height);
  return {
    width: Math.min(160, Math.ceil(width * scale)),
    height: Math.min(120, Math.ceil(height * scale))
  };
}

export class BoxArtCache {
  private static pending: Map<string, Promise<string>> = new Map();
  private static tail: Promise<void> = Promise.resolve();

  // Serialize native decodes and filters. Do not keep PixelMaps alive in the cache.
  static get(path: string): Promise<string> {
    const existing = BoxArtCache.pending.get(path);
    if (existing) return existing;
    const work = BoxArtCache.tail.then(() => BoxArtCache.load(path)).catch((err: Error) => {
      Logger.warn(TAG, `封面背景不可用: ${err.message}`);
      return '';
    });
    BoxArtCache.pending.set(path, work);
    BoxArtCache.tail = work.then(() => {
      BoxArtCache.pending.delete(path);
    });
    return work;
  }

  private static async sourceVersion(path: string): Promise<string> {
    const stat = await fileIo.stat(path);
    const modified = stat.mtimeNs !== undefined ? stat.mtimeNs.toString() : stat.mtime.toString();
    return modified + '-' + stat.size + '-' + stat.ino;
  }

  private static async load(path: string): Promise<string> {
    // Version the URI as well so ArkUI reloads a replaced cover's background.
    const version = await BoxArtCache.sourceVersion(path);
    const dest = path + '.bg40-v2-' + version + '.png';
    try {
      const cached = await fileIo.stat(dest);
      if (cached.size > 0) {
        Logger.debug(TAG, '命中 40×30 背景缓存');
        return dest;
      }
    } catch {
      // First load or cache eviction.
    }

    const data = await BoxArtCache.render(path);
    const temp = dest + '.tmp';
    try {
      const file = await fileIo.open(temp, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        if (await fileIo.write(file.fd, data) !== data.byteLength) throw new Error('背景缓存写入不完整');
      } finally {
        await fileIo.close(file);
      }
      if (await BoxArtCache.sourceVersion(path) !== version) {
        await fileIo.unlink(temp);
        return '';
      }
      await fileIo.rename(temp, dest);
    } catch (err) {
      try { await fileIo.unlink(temp); } catch {}
      throw new Error((err as Error).message);
    }
    Logger.debug(TAG, `生成 40×30 背景缓存 ${data.byteLength} B`);
    return dest;
  }

  private static async render(path: string): Promise<ArrayBuffer> {
    const file = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
    let source: image.ImageSource | undefined;
    let thumb: image.PixelMap | undefined;
    let blurred: image.PixelMap | undefined;
    let packer: image.ImagePacker | undefined;
    try {
      source = image.createImageSource(file.fd);
      const info = await source.getImageInfo();
      thumb = await source.createPixelMap({
        desiredSize: backdropDecodeSize(info.size.width, info.size.height),
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: true
      });
      blurred = await effectKit.createEffect(thumb).blur(3).getEffectPixelMap();
      const size = (await blurred.getImageInfo()).size;
      await blurred.crop({
        x: Math.floor((size.width - WIDTH) / 2),
        y: Math.floor((size.height - HEIGHT) / 2),
        size: { width: WIDTH, height: HEIGHT }
      });
      packer = image.createImagePacker();
      return await packer.packToData(blurred, { format: 'image/png', quality: 100 });
    } finally {
      await packer?.release();
      await blurred?.release();
      await thumb?.release();
      await source?.release();
      await fileIo.close(file);
    }
  }
}
