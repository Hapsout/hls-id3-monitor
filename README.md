# hls-id3-monitor

Petit outil en Bash + Python pour suivre en direct les tags **ID3** (titre,
artiste, station, artwork…) embarqués dans un flux radio **HLS**.

Deux modes de fonctionnement :

- **Mode stream (par défaut)** — démultiplexage continu via `ffmpeg`,
  les changements de tags sont affichés au fil de l'eau.
- **Mode segment** (`-c` / `--continuous`) — téléchargement de chaque
  segment HLS et extraction de **tous** les tags ID3 présents dans
  le segment (utile pour debug et vérification sans dédoublonnage).

## Prérequis

- `bash`
- `python3` (≥ 3.8)
- `ffmpeg` (uniquement pour le mode stream)

## Usage

```bash
./monitor-id3.sh <hls_url> [station_label]
./monitor-id3.sh -c <hls_url> [station_label]
```

Exemples :

```bash
# Mode stream : affiche uniquement les changements
./monitor-id3.sh https://hls.rtl.fr/radio/m6dd_no_token/national/rtl/short/index.m3u8 RTL

# Mode segment : affiche TOUS les tags ID3 trouvés dans chaque segment
./monitor-id3.sh -c https://hls.rtl.fr/radio/m6dd_no_token/national/rtl/short/index.m3u8 RTL
```

Si l'argument `station_label` est omis, l'outil tente de le déduire
de l'URL (segment `/national/<label>/…`).

## Sortie

Chaque bloc affiche notamment :

- `TIT2` — titre du morceau
- `TPE1` — artiste
- `TRSN` — nom de la station
- `TRSO` — propriétaire / diffuseur
- `WORS` — URL officielle de la station
- `WXXX` — frames d'artwork (cover) éventuelles

En mode stream, seuls les **deltas** sont mis en avant
(`+ nouveau champ`, `~ changement de valeur`).
En mode segment, le bloc liste tous les tags du segment courant,
même s'ils sont identiques au précédent.

## Licence

MIT — voir [LICENSE](LICENSE).
