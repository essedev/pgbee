# Launch video

The 53-second video that introduces pgbee under the tagline of the main README. The README plays it from a GitHub attachment, because GitHub shows a player in a README only for uploaded files; this folder keeps the file itself and the reasoning behind it.

| File | What it is |
| --- | --- |
| [`pgbee-launch.mp4`](pgbee-launch.mp4) | H.264 High, 1920x1080, 60 fps, AAC, 52.8 s, 8.7 MB |
| [`pgbee-launch-poster.png`](pgbee-launch-poster.png) | The last frame (logo, tagline, repository), 1920x1080 |

The video was built in code, every frame a pure function of time; its source is not part of this repository.

## Format

- **52.8 s at 100 BPM**: one beat is exactly 36 frames (0.6 s), 88 beats in all. Events sit at least one beat apart while gestures are measured in seconds, so the slow tempo calms the story without slowing the motion.
- **Muted first**: no voice-over. On GitHub, X and LinkedIn the video starts without sound, so every idea has to read on screen.
- **H.264, not HEVC**: HEVC does not play in every browser. The master is H.264 CRF 16 (about 12 MB); the shared file is re-encoded at CRF 20 to stay under GitHub's 10 MB upload limit:

```bash
ffmpeg -i master.mp4 -c:v libx264 -preset slow -crf 20 -profile:v high \
  -pix_fmt yuv420p -movflags +faststart -c:a aac -b:a 160k pgbee-launch.mp4
```

## Story

Problem first, then the product, then how it works. The intro states the problem in concrete terms ("Filling a column with AI usually means a script, a queue and retries.", with three example columns being written), gives the answer ("pgbee does it inside Postgres.") and presents the logo. From there a single table carries the video to the end.

- **The bee is the worker**: it appears only where pgbee writes a value, and when it dies the cell goes back to the queue.
- **The queue is already a honeycomb**: queued cells are dashed hexagons. At the end the written cells gather into that honeycomb and the bee lands in it, becoming the logo as in the intro.
- **Only what pgbee guarantees**: every row filled even if the worker crashes, human edits never overwritten, a new prompt reruns only the model's values, every value has its lineage. Models appear only as data in the lineage card.
- **Question and answer headlines**: in each demonstrative scene the headline opens with a question and answers it in the same slot once the viewer has seen it happen, so the table never breaks for a text-only screen.
- **Real data**: the tickets of [`examples/quickstart.sql`](../../examples/quickstart.sql), with the values a real quickstart run returned (27 September 2026, 0.00085 USD).

## Storyboard

Beats are 0-based. The table and the bee are drawn from the same state in every scene, so the cuts between fill, human, prompt and lineage do not change a pixel.

| Scene | Beats | Headline | What happens |
| --- | --- | --- | --- |
| Intro | 0-20 | (none) | The problem enters word by word, three example columns are written below it, then "pgbee does it inside Postgres." alone. The bee flies in and lands as the mark of the logo; wordmark and tagline follow. |
| Declare | 20-25 | Declare the column once. | A card with two `bee.add_column` calls; Enter. The jobs leave the card as a small hive of dashed hexagons, each flies to its cell and opens into it while the card shrinks into the header. |
| Fill | 25-33 | Inserts queue the work. Rows fill up. | Five tickets arrive with their cells queued; the bee writes the first two rows one column at a time. |
| Crash | 33-41 | What if the worker dies? / Nothing is lost. | The camera closes on row 3; the worker claims its category and dies before writing it ("worker killed", the drums stop). The job is requeued, a new worker starts and finishes the table. |
| Human | 41-51 | What if a person fixes a value? / It's never overwritten. | A pointer clicks the summary of row 1, a person rewrites it, the value is pinned. |
| Prompt | 51-64 | What if you change the prompt? / Only model values rerun. | The prompt card goes from v1 to v2, the model's summaries turn stale, the bee skips the pinned row from the margin and rewrites the others. |
| Lineage | 64-71 | Where did this value come from? / Model, prompt, cost: all recorded. | The last rewritten cell opens into its lineage card, then closes. |
| Recap | 71-77 | No pipeline. Just SQL in Postgres. | The camera pulls back on the finished table; "PostgreSQL 15-18", "Managed or self-hosted" and "OpenRouter, OpenAI or local models" answer the three columns of the intro. |
| End | 77-88 | (none) | The written cells change shape in place and gather into a honeycomb (the pinned one stays chocolate); half a beat of silence; the bee lands, the honeycomb folds into it, it slides into the logo. Tagline, the repository as the call to action, "Open source · PostgreSQL 15-18". |

## Look

- **Palette**: the pgbee brand palette from [`assets/brand/build.py`](../../assets/brand/build.py). Chocolate and chestnut for structure and text, cream background (the same as the social preview), honey only on the bee and on a value at the moment it is written, light blue only on the wings.
- **Type**: JetBrains Mono only, like the wordmark: 800 for headlines, 500-700 for code, table and labels, no ligatures so code reads as written. Nothing under 22 px.
- **Layout**: headline and table form one block centred in the frame; the prompt card sits on the headline's line, to the right; the end block (logo, tagline, repository) is centred and its last frame is the poster.
- **Background**: cream with a faint chestnut dot grid every 32 px that follows the camera at 30%, so camera pushes get depth. Chosen over a honeycomb and ledger lines.
- **Camera**: scale and translation on the world (table, bee, cards, hive), never on the headlines. It moves only where something happens: closer on the crash row, on the cell the person rewrites and on the lineage card, wider for the recap.
- **Mascot and logo**: the bee is drawn from the geometry in `build.py`, the wordmark from the paths of [`assets/brand/pgbee-logo.svg`](../../assets/brand/pgbee-logo.svg).

## Sound

A procedural soundtrack in F major, one chord per bar (F, Dm, Bb, C), mastered to -14 LUFS. The groove plays through fill, from the restart after the crash to the human scene, and in the prompt scene; the drums stop when the bee falls, and half a beat of silence comes before the final landing.

The sonic identity is the bee writing: one note for every written value, on a pentatonic scale that rises row by row and falls during the prompt rewrite. The same four notes play the logo in the intro and at the end.

Three versions were built on the same arrangement, none with bells, glass or mallets: lo-fi (analog pad, soft kick, pluck), felt piano, and synthpop. The final cut uses **synthpop**: four-on-the-floor kick, clap, sixteenth-note hats, eighth-note saw bass, a light arpeggio on each chord, the writes as a short square lead, supersaw stabs.

## Choices along the way

- **Slower than the first drafts**: 120 BPM became 100 and the opening line enters word by word and stays about 6 s, so it can be read. The video grew from 31 s to 53 s.
- **The crash was added** as the most distinctive feature (the failure benchmark in [`bench/failure/`](../../bench/failure/)).
- **Left out**: a budget counter (the cost is already in the lineage card and would compete with the table), provider and backend chips (`decision` and `llm` are pgbee jargon and would crowd the end card), a review queue by confidence (no low-confidence value in the real data), and an install command at the end (`uvx pgbee` installs only the worker; the end card points to the repository instead).
- **Checked frame by frame**: every moving stretch was reviewed at a 2-8 frame step on frames extracted from the delivered mp4, and every file was scanned for single-frame flicker before delivery. A contact sheet at 30 frames had hidden a bug where the bee jumped to a corner for a few frames.
