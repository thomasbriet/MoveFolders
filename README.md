# MoveFolders

MoveFolders is een macOS AppKit tool om projectmappen tussen volumes/netwerkschijven over te zetten met rsync, post-verify, mismatch-afhandeling en optionele bronverwijdering.

De releasebuild is voor Apple silicon en vereist macOS 11 of nieuwer. Automatisch starten via de systeemlogin-iteminstelling vereist macOS 13 of nieuwer.

De app onthoudt de 5 laatst gebruikte bron- en doelpaden, ondersteunt favorieten voor bron/doel/opties, kan mislukte of geannuleerde overdrachten hervatten, en ondersteunt meerdere eenrichtings-syncprofielen zolang de app draait. Het syncvoortgangsscherm volgt automatisch een actief profiel wanneer het geselecteerde profiel niet draait, terwijl de profielvelden op de handmatige selectie blijven staan. De getoonde actieve sync kan afzonderlijk worden gestopt zonder andere profielen te onderbreken. Tijdens sync wordt de wijzigingsdatum direct na ieder volledig overgezet bestand expliciet hersteld en gecontroleerd. Daardoor slaat een volgende run reeds afgeronde bestanden over, ook wanneer de vorige sync tussentijds op bijvoorbeeld 80% is gestopt. Na een volledig afgeronde overdracht worden ook de wijzigingsdatums van alle geraakte mappen van de diepste map naar boven hersteld. Sync-profielen proberen ontbrekende netwerkschijven stil opnieuw te verbinden met oplopende wachttijden van 1, 5, 15, 30 en 60 minuten en gaan automatisch verder zodra de mappen weer beschikbaar zijn. Zowel sync- als koppelfoutentellers worden bij een herstart van de app gereset; een succesvolle sync of koppeling reset de betreffende teller eveneens. De stille koppeling toont geen Finder- of inlogvenster en gebruikt reeds beschikbare macOS-Sleutelhangergegevens. Bestandsnamen met accenten worden bij sync naar netwerkschijven genormaliseerd. SFM-naamvarianten die verschillende SMB-servers anders tonen, zoals `` en `>`, worden apart herkend en beschermd zodat hetzelfde bestand niet telkens wordt verwijderd en opnieuw overgezet. Tijdelijke InDesign-lockbestanden (`.idlk`) worden bij sync overgeslagen en op het doel beschermd tegen `--delete`, zodat een geopend document geen rsync-code 23 veroorzaakt. Unix-eigenaar en -groep worden bij SMB-syncs niet gekopieerd, omdat deze waarden per Mac en server kunnen verschillen en anders terugkerende metadatameldingen veroorzaken. De uitvoer van langdurige rsync-opdrachten wordt thread-safe en begrensd verwerkt, zodat afsluiten van een commando niet met de live lezer botst en de geheugengroei beperkt blijft. Via `Instellingen…` kan MoveFolders bij het inloggen starten en verborgen in de menubalk blijven draaien. Het menubalkmenu biedt status, handmatige sync, pauzeren/hervatten en toegang tot het log. Lege geselecteerde bronmappen kunnen standaard automatisch worden overgeslagen. Kan een bronmap na afloop niet worden verwijderd doordat submappen alleen-lezen zijn, dan biedt de samenvatting aan die mappen weer schrijfbaar te maken en de bron alsnog op te ruimen; dat gebeurt alleen nadat opnieuw is vastgesteld dat ieder bronbestand met dezelfde grootte en datum op het doel staat. Een persistent overdrachtslog registreert per bestand of het wel of niet is overgezet en is via de knop `Log` te openen. Het log staat in `~/Library/Logs/MoveFolders/overdrachten.log`. Bij 50 MB wordt het weggezet als `overdrachten.1.log`; de vier meest recente archieven blijven bewaard. `.DS_Store`-bestanden worden nooit gesynchroniseerd, maar houden het verwijderen van een verder lege map op het doel niet meer tegen.

In `Move folders` loopt er altijd hoogstens één overdracht tegelijk. Start je tijdens een lopende overdracht een nieuwe selectie, dan komt die achteraan in een wachtrij en begint automatisch zodra de vorige klaar is. De knop `Wachtrij` toont alle wachtende opdrachten met bron, doel, aantal mappen en de opties waarmee ze zijn klaargezet; afzonderlijke opdrachten kunnen daar worden verwijderd of de hele wachtrij kan worden gewist. Iedere opdracht gebruikt de opties zoals die golden op het moment van starten of in de wachtrij zetten, zodat het instellen van een volgende opdracht een lopende overdracht niet verandert. De wachtrij blijft bewaard tussen sessies: na een herstart of crash vraagt MoveFolders of de bewaarde wachtrij moet worden gestart, blijven staan of gewist; starten gebeurt nooit uit zichzelf. Een opdracht waarvan de bron- of doelmap niet beschikbaar is, bijvoorbeeld na het loskoppelen van een schijf, blijft klaarstaan in plaats van te starten. Tussen wachtrij-opdrachten verschijnt geen samenvatting: de volgende opdracht start direct en na de laatste volgt één gezamenlijke samenvatting van de hele reeks. Zolang een overdracht of wachtrij loopt, starten er geen automatische syncs. Een sync die al bezig was, wordt gestopt en start direct opnieuw zodra de overdracht klaar is. `Sync nu` is dan geblokkeerd met een melding.

Zie [CHANGELOG.md](CHANGELOG.md) voor alle releasewijzigingen.

## Broncode

De app staat in `Sources/`. `Controller.swift` bevat de klasse met alle eigenschappen; de functies zijn per onderwerp verdeeld over extensions:

- `Controller+MainWindow.swift`: hoofdvenster, bron/doel-lijsten, paden, favorieten
- `Controller+Transfer.swift`, `+Verify.swift`, `+SourceCleanup.swift`: overdracht, controle achteraf, bron opruimen
- `Controller+Queue.swift`: wachtrij
- `Controller+Sync.swift`, `+SyncRun.swift`, `+SyncSFM.swift`: syncprofielen, scheduler, uitvoeren, SMB-naamvarianten
- `Controller+Network.swift`: netwerkschijven koppelen
- `Controller+Rsync.swift`, `+Progress.swift`: rsync-opties en -processen, voortgang
- `Controller+Log.swift`, `+Updates.swift`, `+Settings.swift`, `+MenuBar.swift`: log, updates, instellingen, menubalk

## Build

```bash
./scripts/build_release.sh 0.10.0
```

Dit maakt lokaal:

- `MoveFolders.app`
- `MoveFolders_v0.10.0_share.zip`
- `MoveFolders_v0.10.0_installer.pkg`

## Updates

De app controleert bij iedere start automatisch op een nieuwere GitHub Release en toont alleen een melding wanneer een update beschikbaar is. De knop `Updates` kan dezelfde controle handmatig uitvoeren en de `.pkg` installer openen. Het updatevenster toont daarbij de wijzigingen uit `CHANGELOG.md` van de nieuwe release; zijn er versies overgeslagen, dan verschijnen alle tussenliggende versies onder elkaar. Installeren wordt geblokkeerd zolang een overdracht of sync actief is, zodat een actieve rsync-run en het bijbehorende datumherstel niet halverwege worden afgebroken.

Voor gebruik moet in `Sources/Controller.swift` deze constante worden ingesteld:

```swift
let updateGitHubOwner = "thomasbriet"
let updateGitHubRepo = "MoveFolders"
```

Publiceer nieuwe installers als GitHub Release assets, bijvoorbeeld met tag `v0.8.3`, `v0.8.4`, enzovoort.

Vanaf versie `0.6` installeert de package altijd naar `/Applications/MoveFolders.app`. Oudere appbundles zoals `/Applications/MoveFolders_v0.5.app` worden tijdens installatie opgeruimd.

## Automatisch starten en menubalk

Open `MoveFolders → Instellingen…`:

- `Start MoveFolders bij inloggen` gebruikt op macOS 13 en nieuwer de door macOS beheerde login-iteminstelling. Plaats de app daarvoor in `/Applications` (Programma’s).
- `Start zonder hoofdvenster in de menubalk` opent bij een volgende start alleen het menubalkicoon.
- `Automatische syncs pauzeren` stopt nieuwe geplande syncs en reconnectpogingen. Een lopende sync wordt eerst afgerond; `Sync nu` blijft bruikbaar.

## Automatische release

GitHub Actions bouwt en uploadt release-assets automatisch:

- Push een tag zoals `v0.5`, of
- Start in GitHub `Actions` -> `Build release` -> `Run workflow` en vul bijvoorbeeld `0.4` in.

De workflow maakt of update de GitHub Release en uploadt:

- `MoveFolders_v<versie>_installer.pkg`
- `MoveFolders_v<versie>_share.zip`

## Release checklist

1. Werk versie aan met `./scripts/build_release.sh <versie>`.
2. Commit bronwijzigingen.
3. Push naar GitHub.
4. Tag en push de release, bijvoorbeeld `git tag -a v0.5 -m "MoveFolders v0.5"` en `git push --tags`.
