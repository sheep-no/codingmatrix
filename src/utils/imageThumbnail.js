export async function createImageThumbnailInfo(file, maxDimension = 320) {
  if (!(file instanceof Blob) || typeof createImageBitmap !== 'function') {
    return { thumbnail: '', width: 0, height: 0 }
  }

  const bitmap = await createImageBitmap(file)
  try {
    const scale = Math.min(1, maxDimension / Math.max(bitmap.width, bitmap.height))
    const canvas = document.createElement('canvas')
    canvas.width = Math.max(1, Math.round(bitmap.width * scale))
    canvas.height = Math.max(1, Math.round(bitmap.height * scale))
    const context = canvas.getContext('2d')
    if (!context) return { thumbnail: '', width: bitmap.width, height: bitmap.height }
    context.drawImage(bitmap, 0, 0, canvas.width, canvas.height)
    return {
      thumbnail: canvas.toDataURL('image/webp', 0.78),
      width: bitmap.width,
      height: bitmap.height
    }
  } finally {
    bitmap.close?.()
  }
}

export async function createImageThumbnail(file, maxDimension = 320) {
  const info = await createImageThumbnailInfo(file, maxDimension)
  return info.thumbnail
}
