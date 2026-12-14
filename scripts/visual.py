"""Porównanie PNG w tej samej wersji macOS. Wzorce są wyłącznie lokalne."""
import sys
from pathlib import Path
from PIL import Image, ImageChops

def views(folder):
    return {p.relative_to(folder) for p in folder.glob('*/*.png')}

def check(out, baseline):
    files = views(out)
    names = [{f.name for f in files if f.parent.name == lang} for lang in ('pl', 'en')]
    if not names[0] or names[0] != names[1]:
        raise ValueError('Brak widoków lub różne zestawy PL i EN')
    if baseline and views(baseline) != files:
        raise ValueError(f'Zmiana zestawu widoków: {files ^ views(baseline)}')
    changed = []
    for path in sorted(files):
        img = Image.open(out / path).convert('RGB')
        low, high = img.convert('L').getextrema()
        if min(img.size) < 80 or high - low < 30:
            raise ValueError(f'Pusty lub zbyt mały widok {path}')
        if baseline:
            old = Image.open(baseline / path).convert('RGB')
            if img.size != old.size:
                changed.append(f'{path} {old.size} → {img.size}')
                continue
            diff = ImageChops.difference(img, old)
            mask = diff.convert('L').point(lambda v: 255 if v > 24 else 0)
            ratio = mask.histogram()[255] / (img.width * img.height)
            if ratio > 0.005:
                diff.save(out / ('diff-' + path.parent.name + '-' + path.name))
                changed.append(f'{path} {ratio:.2%}')
    if changed:
        raise ValueError('Obejrzyj różnice:\n' + '\n'.join(changed))
    print(len(files), 'widoków OK.', 'Porównano ze wzorcem.' if baseline else 'Bez wzorca.')

if __name__ == '__main__':
    check(Path(sys.argv[1]), Path(sys.argv[2]) if sys.argv[2:] and sys.argv[2] else None)
