# Analisi: idea, mercato, concorrenza

Stato al 26 settembre 2026, panorama riverificato il 26 dicembre 2026. Fonti in coda al file.

## L'idea in una frase

Colonne derivate affidabili per PostgreSQL: dichiari che una colonna si ricava da altre colonne tramite un modello (classificazione, estrazione strutturata, riassunto, embedding), e il database si occupa di coda, batch, retry, versionamento di prompt e modello, lineage per riga, confidenza e override umano. Il modello è uno dei backend possibili, non il prodotto.

## Cosa non è

Non è "una funzione SQL che chiama l'LLM". Quella esiste da anni (pgai, pg_ai, postgres-llm, Cortex, Databricks AI functions) ed è semplice da scrivere. Il valore sta nella parte che nessuno copre per intero: la garanzia che ogni riga prima o poi abbia il suo valore, che si sappia quale modello e quale prompt l'hanno prodotto, che cambiare il prompt ricalcoli solo ciò che serve, e che una correzione umana non venga sovrascritta.

## Perché ora

- Postgres assorbe lo stack: vettori, code, cron, search. Chi ha un job batch Python che etichetta righe lo vuole eliminare, non mantenere.
- Airtable (Field Agents) e Notion (AI Autofill) hanno reso "la colonna che si compila da sola" una feature attesa. Nessuno la offre a chi ha un Postgres.
- Il concorrente più vicino ha lasciato lo spazio: pgai di Timescale è archiviato (non mantenuto da febbraio 2026, repo in sola lettura da maggio) e Tiger Cloud ha rimosso vectorizer e funzioni `ai.*` il 30 giugno 2026, consigliando di spostare le chiamate ai provider nel codice applicativo. Il motivo del ritiro non è dichiarato.

## Il dubbio da sciogliere

L'uscita di Timescale ammette due letture. La prima: non c'è domanda pagante, chi lavora seriamente preferisce il job in codice. La seconda: l'architettura sincrona "il DB chiama il provider" era il problema (governance, rate limit, latenza dentro la transazione) e Timescale ha preferito tornare al core invece di riprogettare. Il vectorizer, che aveva già coda e worker esterno, è morto insieme alle funzioni sincrone: questo pesa a favore della prima lettura. Il progetto nasce come esperimento a tempo per rispondere a questa domanda, non come prodotto deciso.

## Panorama verificato

| Chi | Cosa fa | Cosa manca rispetto all'idea |
|---|---|---|
| pgai (Timescale) | Funzioni SQL sincrone verso i provider più vectorizer con coda e worker Python | Archiviato. Solo embedding nel vectorizer, niente versioning per riga, confidenza, override |
| Supabase automatic embeddings | Guida da assemblare: trigger, pgmq, pg_cron, Edge Function. Batch e retry | Solo embedding. Niente versioning, confidenza, override, ricalcolo al cambio config. Non è un prodotto |
| pg_vectorize (Tembo) | Attivo. Embedding job su pgmq con worker | Solo embedding |
| PgCortex | Trigger, outbox transazionale, worker esterno, versioni dei prompt: la stessa architettura di pgbee | Progetto di una persona, nato a febbraio 2026 e senza seguito visibile. Nella sua documentazione non si parla di override umani né di ricalcolo selettivo |
| postgres-llm (ora InterfazeAI, prima JigsawStack) | Trigger, coda, pg_cron, output JSON strutturato, retry | Niente batch, versioning, confidenza, override. Il DB chiama fuori via estensione `http` |
| AlloyDB, auto vector embeddings | `ai.initialize_embeddings`: colonna di embedding mantenuta, con aggiornamento incrementale manuale o nella transazione. In GA da marzo 2026 | Solo embedding, solo su Google Cloud |
| PostgresML | Modelli dentro Postgres con GPU | Altro problema (inferenza in-DB), pesante da operare |
| SQLite-AI (SQLite Cloud) | Modelli GGUF locali, embedding, chat, Whisper da SQL | Funzioni da chiamare, non colonne mantenute |
| Snowflake, dynamic tables con funzioni AI | Tabelle derivate che chiamano il modello solo per le righe nuove o con input cambiato (`CUSTOM_INCREMENTAL`): l'idea di colonna mantenuta, in un warehouse | Warehouse, con ritardo di refresh. Nessuna correzione umana da rispettare né coda di revisione, per quanto si legge nella documentazione |
| BigQuery, autonomous embedding generation | Colonna di embedding generata e tenuta aggiornata in background, in anteprima | Warehouse, solo embedding |
| Databricks | `ai_classify`, `ai_extract` nelle query | Warehouse. L'aggiornamento incrementale con queste funzioni non è stato verificato |
| Airtable Field Agents, Notion Autofill | La stessa idea lato no-code | Chiusi, SaaS, nessuna versione per sviluppatori |

La colonna mantenuta da un modello non è più un'idea solo nostra: i warehouse la offrono, AlloyDB la offre per gli embedding, e PgCortex ha la stessa architettura su Postgres. Fra i progetti guardati, nessuno mette insieme su un Postgres qualunque i tre pezzi su cui poggia pgbee: correzioni umane che non si perdono, lineage per riga con la versione che ha prodotto il valore, ricalcolo di ciò che è cambiato e solo di quello. È un vantaggio di esecuzione, non un fossato: chi ha già la coda può aggiungerli, e un outbox scritto con tutte le guardie arriva agli stessi risultati (sotto, prova sotto guasti).

## Perimetro

Quattro backend e basta: `llm` (classificazione, estrazione strutturata, riassunto), `decision` (modelli a risposta tipizzata con probabilità calibrate, per classificazione e flag), `embedding` (vettori per la ricerca semantica) e `custom` (un worker dell'utente calcola il valore). Sono lo stesso meccanismo: un valore derivato da colonne sorgente, prodotto fuori dal database, da tenere aggiornato. Cambiare il modello di embedding e rifare tutti i vettori è la stessa operazione di cambiare un prompt. Fuori perimetro, per scelta (`DECISIONS.md` #10): job senza riga di destinazione, cron, workflow, join semantici, ricerca e RAG (li fanno pgvector e Postgres, noi li alimentiamo), memoria conversazionale, agenti.

## Perché Postgres e non SQLite (per ora)

Il fossato è asincrono: coda, batch, retry, concorrenza tra worker. SQLite è una libreria senza processo proprio, quindi il lavoro in background lo deve guidare l'app host. Un'estensione SQLite validerebbe il modello dati ma non la parte difficile. SQLite resta un secondo prodotto con lo stesso modello concettuale (app locali, agenti, tool desktop), da affrontare quando il modello è stabile.

## Perché non "il DB chiama fuori"

- Le aziende con dati sensibili vietano che il processo database apra connessioni verso terzi.
- Senza un punto centrale non si loggano i dati inviati, non si maschera PII, non si impongono quote.
- I Postgres gestiti (RDS, Supabase, Neon) non caricano estensioni compilate arbitrarie: un'estensione in SQL puro si installa ovunque.

Quindi: l'estensione possiede catalogo, coda, lineage e regole; un worker esterno, sotto il controllo di chi lo installa, preleva i job e parla con i modelli. Il contratto tra i due è SQL pubblico, così un'azienda può scrivere il proprio worker dietro il proprio gateway.

## Confronto modelli per la classificazione (26 settembre 2026)

Otto modelli: sette LLM scelti incrociando l'indice di intelligenza e il tempo al primo token di Artificial Analysis (snapshot pubblico giornaliero, la chiave API fornita risultava non valida) con prezzi e supporto dell'output strutturato su OpenRouter, più Jev (TypeSafe) aggiunto dopo come modello di decisione. Misurati con `demo/compare_models.py` sulle colonne `urgency` e `category` dei 21 ticket della demo, contro le etichette di `demo/gold.json`. Campione piccolo: una riga vale il 5 per cento, le differenze sotto il 10 per cento non sono significative. Costo per 42 chiamate.

| Modello | Reasoning | Accuratezza | USD | Latenza media |
|---|---|---|---|---|
| typesafe/jev-1.13 (backend `decision`) | n/a | 100% | 0,0008 | 0,4 s |
| xiaomi/mimo-v2.6-pro | off | 100% | 0,0023 | 2,3 s |
| openai/gpt-6-luna | low | 100% | 0,0018 | 1,5 s |
| anthropic/claude-haiku-4.5 | default | 100% | 0,0213 | 1,2 s |
| deepseek/deepseek-v4.1-flash | off | 98% | 0,0023 | 1,1 s |
| google/gemini-3.7-flash | low | 98% | 0,0267 | 2,5 s |
| z-ai/glm-5.3-flash | low | 98% | 0,0016 | 2,1 s |
| mistralai/ministral-14b-2512 | n/d | 93% | 0,0007 | 0,7 s |

Letture: sul compito "classifica una riga corta" i modelli piccoli del 2026 sono equivalenti a Haiku 4.5 a un decimo del costo; Gemini Flash a effort low produce comunque migliaia di token di reasoning e costa come Haiku; GLM 5.3 Flash non permette di disattivare il reasoning (errore 400, il job finisce `dead`, comportamento corretto); Ministral 14B sbaglia dove serve giudizio (URGENTE scritto dal cliente su una richiesta amministrativa). Il default della demo passa a `openai/gpt-6-luna` con effort low. La confidenza auto-riportata è risultata quasi sempre 0,85 o più, anche sulle risposte sbagliate: conferma la decisione #6 di chiamarla euristica. Su 21 righe era una lettura fragile: sui 3000 reclami della prova sul campo (sotto) la confidenza di gpt-6-luna separa i casi dubbi quasi quanto quella di Jev.

## Modelli di decisione: TypeSafe Jev

Jev (TypeSafe AI, accesso anticipato dal 15 settembre 2026) non è un LLM: in un passaggio parallelo risponde a domande tipizzate, scelta fra classi, vero/falso, punteggio su rubrica, con probabilità calibrate, in 70-500 ms, a 0,042 $ per milione di token in ingresso e output gratuito. È esattamente la forma "classificatore con confidenza vera" che il progetto voleva fin dall'inizio, e ha portato al backend `decision` (`DECISIONS.md` #12).

Accesso: le registrazioni dirette su TypeSafe sono sospese dal 22 settembre 2026 per la domanda; OpenRouter lo serve sull'endpoint `POST /api/alpha/decisions` con il modello `typesafe/jev-1.13`, quindi basta la chiave OpenRouter. Attenzione a `typesafe/jev-router` su OpenRouter: è un router generico verso LLM (la prova è finita su gpt-6-luna), non Jev.

Sui 21 ticket: 100 per cento su urgency e category, 0,0008 $ per 42 domande (28 volte meno di Haiku 4.5), 0,4 s a chiamata. La confidenza media è 0,93 e la minima 0,40: le cinque risposte sotto 0,8 sono i ticket 7, 9, 13, 14 e 19, cioè quattro dei cinque casi che anche le etichette di riferimento considerano ambigui. Quando il ticket è ambiguo il numero scende davvero, ed è questo che rende utile la coda di revisione. Il confronto con gli LLM fatto su questi 21 ticket non ha retto su 3000 righe: vedi la prova sul campo. Limiti dichiarati dal produttore: niente generazione di testo, 255 classi al massimo, inglese come lingua primaria (l'italiano ha funzionato sul campione), aritmetica e date deboli, sensibile a istruzioni iniettate nel testo. Una chiamata può contenere molte domande sullo stesso stato quasi allo stesso costo: più colonne `decision` sulla stessa riga vanno in una chiamata sola (`DECISIONS.md` #14).

## Prova sul campo: 3000 reclami CFPB (26 settembre 2026)

Testi veri: reclami di consumatori al regolatore finanziario statunitense (CFPB Consumer Complaint Database, pubblico dominio, copia Hugging Face `BEE-spoke-data/consumer-finance-complaints`), 2022-2024, in inglese, campione stratificato di 333 reclami per ciascuno di nove prodotti (`demo/cfpb/prepare.py`, `sample.jsonl.gz`). Quattro colonne derivate su una tabella: prodotto con Jev, prodotto con gpt-6-luna, "il consumatore ha perso soldi?" con Jev nella stessa chiamata del prodotto, embedding. Il worker è il processo vero `pgbee run`, batch 50, concorrenza 8 (`demo/cfpb/field_test.py`, risultati in `demo/cfpb/results.json`).

| Colonna | Backend | Costo per 1000 righe | Latenza media | Esito |
|---|---|---|---|---|
| product_jev | decision | 0,019 $ | 0,32 s | 3000 done, 0 retry |
| money_lost | decision (stessa chiamata) | 0,019 $ | 0,32 s | 3000 done, 0 retry |
| product_llm | llm, effort low | 0,093 $ | 1,81 s | 3000 done, 0 retry |
| embedding | embedding, lotti da 100 | 0,005 $ | 0,04 s | 3000 done, 0 retry |

Totale 0,41 $ per 12.000 job in 17,5 minuti (11,4 job al secondo, limitati dalla latenza dell'LLM), nessun job `dead`, nessun budget toccato, coda tenuta intorno a un chunk per colonna dal backfill incrementale.

Accordo con il prodotto scelto dal consumatore: 79,2 per cento Jev, 79,7 per cento LLM; i due concordano fra loro sull'88,8 per cento delle righe. L'etichetta è rumorosa: la confusione più frequente (100 casi) è "recupero crediti" letto come "report di credito", e in quattro dei cinque esempi guardati il testo chiede di cancellare voci dal report di credito, quindi la risposta del modello è difendibile. Il 79 per cento è accordo con un'etichetta imprecisa, non l'accuratezza: senza etichette riviste a mano non si può dire di quanto quella vera sia più alta, né dimostrare che lo sia.

Confidenza contro correttezza:

| Fascia | Jev: righe | Jev: accordo | LLM: righe | LLM: accordo |
|---|---|---|---|---|
| sotto 0,5 | 113 | 35 % | 44 | 32 % |
| 0,5-0,7 | 231 | 44 % | 87 | 43 % |
| 0,7-0,9 | 316 | 59 % | 422 | 59 % |
| 0,9 e oltre | 2340 | 88 % | 2447 | 86 % |

Letture:
- Sulla classificazione Jev vale quanto un LLM piccolo e costa un quinto per domanda, a un sesto della latenza; la seconda domanda sulla stessa riga non aggiunge costo di testo (2 domande per chiamata in media).
- La confidenza di entrambi separa i casi dubbi. La tesi dei 21 ticket, "l'LLM dice sempre 0,85 o più", non regge su testi veri e più lunghi con gpt-6-luna. Jev resta un po' migliore nel concentrare gli errori sotto soglia: con soglia 0,9 la coda di revisione di Jev prende il 22 per cento delle righe e circa metà dei suoi errori, quella dell'LLM il 18 per cento delle righe e circa il 41 per cento dei suoi errori.
- Il meccanismo ha retto al volume senza interventi: backfill a chunk, fratelli `decision` nella stessa chiamata, tetti di spesa, embedding a lotti, zero errori da gestire.
- Difetto trovato e corretto: Jev (mediana 305 ms) ha impiegato 749 s per le sue 3000 righe, l'embedding (33 ms) 751 s, l'LLM 967 s. Il worker prendeva batch misti e aspettava la fine di tutto il batch, quindi i backend veloci avanzavano al passo dell'LLM. Con un ciclo e una connessione per backend (`DECISIONS.md` #20), rilanciato su 600 reclami (`results-600.json`): Jev finisce in 28 s, l'embedding in 21, l'LLM in 144, contro tempi quasi uguali per tutti prima.

## Prova sotto guasti: pgbee contro il job nel codice (27 settembre 2026)

Risponde alla prima lettura del dubbio ("chi lavora seriamente preferisce il job in codice") sul piano tecnico, non su quello della domanda. `bench/failure/` fa girare lo stesso carico su pgbee e su due progetti nel codice applicativo con una coda buona (durevole, con lease e retry): "salva, poi accoda" e outbox transazionale. Modello finto deterministico, costo zero. Guasti uguali per tutti: SIGKILL di applicazione o worker ogni ~60 operazioni, due interruzioni della coda esterna, prompt cambiato a metà, modifiche fatte da uno script che scavalca l'applicazione, correzioni umane sul 3 per cento delle righe. Su 2000 righe e tre seed pgbee chiude a zero su righe senza valore, valori vecchi creduti buoni e correzioni sovrascritte; "salva, poi accoda" lascia 1-4 righe vuote, 30-49 valori vecchi e perde 20-27 correzioni su 56-60; l'outbox chiude solo le righe vuote (15-44 valori vecchi, 21-30 correzioni perse). Numeri e scelte in `bench/README.md`.

Riverificata il 26 dicembre 2026 con una seconda fase (modifiche annullate subito dopo) e un quarto sistema, l'outbox con tutte le guardie: pgbee e l'outbox con le guardie chiudono a zero, gli altri due lasciano 6-19 valori vecchi e perdono 26-39 correzioni su 55-58. La versione precedente di pgbee, sulla seconda fase, lasciava 42 valori sbagliati (corretto nello 0018).

Letture:
- Il confronto con l'outbox completo dice che il vantaggio di pgbee è il lavoro già fatto e provato, non un risultato irraggiungibile: chi scrive tutte le guardie arriva agli stessi zeri.
- Le perdite dei progetti nel codice non vengono dalla coda ma da ciò che il codice non sa: quale versione di prompt e di testo ha prodotto un valore, e se un valore l'ha scritto una persona. È esattamente la parte che pgbee mette nel database.
- I valori vecchi crescono con l'attesa in coda (le prove giravano su una macchina carica); gli zeri di pgbee non dipendono dai tempi.
- La prova ha trovato un deadlock in pgbee fra l'UPDATE dell'applicazione e `complete_job`, che poteva far fallire una scrittura dell'utente: corretto nello 0014 prima di misurare. Il test di carico va rifatto a ogni cambio del contratto.
- Non dice nulla sulla domanda: che il problema esista e sia risolto non prova che qualcuno lo voglia comprare o adottare. Quello si verifica solo con utenti esterni.

## Criterio di uscita

La demo mostra il ciclo completo su dati realistici: inserimento, coda, batch, retry sotto errore, cambio prompt con ricalcolo selettivo, override umano che resta. Se il ciclo regge senza interventi manuali e l'esperienza "aggiungi la colonna e non tocchi più niente" convince, si passa alla fase prodotto (worker compilato, chunking, SQLite; il packaging è arrivato prima, `DECISIONS.md` #18). Altrimenti si chiude e resta il modello concettuale.

## Fonti

- pgai, repository archiviato: https://github.com/timescale/pgai
- Tiger Data, deprecazione vectorizer e chiamate LLM in-database: https://www.tigerdata.com/docs/deploy/tiger-cloud/vectorizer-deprecation
- Supabase, automatic embeddings: https://supabase.com/docs/guides/ai/automatic-embeddings
- pg_vectorize: https://github.com/tembo-io/pg_vectorize
- PgCortex: https://github.com/supreethr/pgcortex
- postgres-llm: https://github.com/InterfazeAI/postgres-llm
- AlloyDB, auto vector embeddings: https://docs.cloud.google.com/alloydb/docs/ai/generate-manage-auto-embeddings-for-tables
- BigQuery, autonomous embedding generation: https://docs.cloud.google.com/bigquery/docs/autonomous-embedding-generation
- PostgresML: https://github.com/postgresml/postgresml
- SQLite-AI: https://www.sqlite.ai/sqlite-ai
- Snowflake Cortex AI functions: https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql
- Snowflake, funzioni AI nelle dynamic tables: https://docs.snowflake.com/user-guide/dynamic-tables/ai-functions
- Airtable AI fields: https://support.airtable.com/docs/using-airtable-ai-in-fields
- Notion AI autofill: https://www.notion.com/help/autofill
