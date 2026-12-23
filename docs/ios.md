# Nokia C5-00 ir E52 jūsų iPhone telefone

Programa „Nokia telefonai“ paleidžia tikrą Nokia C5-00 arba E52 programinę įrangą. Ji pritaikyta naudotis su „VoiceOver“. Reikia iPhone su iOS 15 ar naujesne sistema.

**Svarbu:** su tikru iPhone programa dar nebandyta. Emuliatorius ir telefono paruošimas išbandyti kompiuteryje, o programos langai – iPhone simuliatoriuje be Nokia programinės įrangos.

Programoje nėra nei Nokia programinės įrangos, nei „Mobile Speak“. Viską įkeliate patys, ir tai lieka tik jūsų iPhone.

## Ko reikės

- Kompiuterio su „Windows“ arba „macOS“ ir nemokamos „Apple“ paskyros.
- Savo telefono programinės įrangos: aplanko arba ZIP failo su `.fpsx` failais arba su `compressed_files.dpc`. C5-00 turi būti RM-645, E52 – RM-469.
- Jei norite „Mobile Speak“: savo „Mobile Speak“ ir balso failų (`.sis` arba `.sisx`).
- Apie 1,5 GB laisvos vietos kiekvienam telefonui.

## 1. Įdiegti per „AltStore“

1. Kompiuteryje įdiekite „AltServer“, o iPhone telefone – „AltStore Classic“. Tiksli „AltStore“ instrukcija anglų kalba: [„Windows“](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows), [„macOS“](https://faq.altstore.io/altstore-classic/how-to-install-altstore-macos). „Apple“ paskyros slaptažodį įvedate tik „AltServer“ programoje, mūsų programa jo neprašo.
2. iPhone nustatymuose, skiltyje „Privatumas ir sauga“, įjunkite kūrėjo režimą (angl. „Developer Mode“). Jo reikia nuo iOS 16.
3. „AltStore“ programoje pridėkite šaltinį (angl. „Source“):
   `https://raw.githubusercontent.com/vytska69/nokia-emu/main/ios/altstore.json`
4. Šaltinyje pasirinkite „Nokia telefonai“ ir įdiekite.

Galima ir be šaltinio: iPhone telefone atsisiųskite [NokiaEmu.ipa](https://github.com/vytska69/nokia-emu/releases/download/ios-latest/NokiaEmu.ipa), tada „AltStore“ kortelėje „My Apps“ spauskite pliuso mygtuką ir pasirinkite šį failą.

Su nemokama paskyra programa galioja 7 dienas ir vienu metu gali būti ne daugiau kaip 3 tokios programos ([„AltStore“ paaiškinimas](https://faq.altstore.io/altstore-classic/your-altstore)). „AltStore“ pratęsia galiojimą, kai iPhone ir kompiuteris su „AltServer“ yra tame pačiame „Wi-Fi“ tinkle. Tai galima padaryti ir mygtuku „Refresh All“. Pratęsus telefonų duomenys lieka. Ištrynus programą, dingsta ir jie.

## 2. Įkelti programinę įrangą

1. Failus perkelkite į iPhone, kad juos matytumėte programoje „Failai“.
2. Atidarykite „Nokia telefonai“ ir pasirinkite C5-00 arba E52.
3. Pasirinkite „Įkelti iš ZIP failo“ arba „Įkelti iš aplanko“ ir nurodykite failą ar aplanką. RAR archyvą geriau iš anksto išpakuoti arba perdaryti į ZIP.
4. Jei norite „Mobile Speak“, pasirinkite „Įkelti programas (.sis)“ ir nurodykite „Mobile Speak“ bei balso failus. Jie nukopijuojami į telefono atminties kortelę.

## 3. Įjungti JIT – greitąjį režimą

JIT yra „Apple“ leidimas programai vykdyti pačios sukurtą kodą. Be jo telefonas veikia daug lėčiau.

- **iOS 17.4 ir naujesnė:** naudokite „StikDebug“. Kaip ją įdiegti ir vieną kartą susieti su kompiuteriu, aprašyta [„StikDebug“ puslapyje](https://github.com/StephenDev0/StikDebug) anglų kalba. Paskui programoje „Nokia telefonai“ atidarykite savo telefoną ir pasirinkite „Įjungti su StikDebug“. Grįžę išgirsite „Greitasis režimas įjungtas“.
- **Senesnė iOS:** „AltStore“ kortelėje „My Apps“ ilgai palaikykite „Nokia telefonai“ ir pasirinkite „Enable JIT“. Kompiuteris su „AltServer“ turi būti tame pačiame tinkle ([instrukcija](https://faq.altstore.io/altstore-classic/enabling-jit/altjit)).

JIT įjunkite **prieš** įjungdami telefoną. Jo reikia kaskart, kai programa buvo visiškai uždaryta.

**Be JIT** programa pati pasirenka lėtesnį variklį. Telefonas veikia taip pat, bet įsijungia ne per minutę, o greičiausiai per kelias ar keliolika minučių, meniu atsiliepia lėčiau, o garsas gali trūkinėti. Tikslaus greičio iPhone telefone dar niekas nematavo.

## 4. „Paruošti telefoną“

Naujas telefonas pirmą kartą klausia šalies, datos ir laiko, o „Mobile Speak“ dar nekalba. Tai gali atlikti programa:

1. Atidarykite savo telefoną programoje ir pasirinkite „Paruošti telefoną“.
2. Patikrinkite, ar parinkti teisingi ekrano skaityklės ir balso failai. Jei failų kortelėje nėra, bus paruoštas tik pats telefonas.
3. Pasirinkite „Pradėti ruošimą“. „VoiceOver“ sakys, kas daroma.
4. Pabaigoje išgirsite „Telefonas paruoštas“, ir toliau kalbės „Mobile Speak“.

Kompiuteryje tai trunka 8–10 minučių. iPhone gali užtrukti ilgiau, ypač be JIT. Neužrakinkite iPhone ir neišeikite iš programos. Jei išeisite, telefonas sustos, o grįžus tęs.

Ką verta žinoti:

- Programos sertifikatas senas, todėl diegimo metu telefone nustatoma 2022 metų data. Po diegimo grąžinama tikra.
- „Mobile Speak“ licencija neapeinama. Be jos veikia tik bandomasis laikas.
- Angliškoje C5-00 programinėje įrangoje lietuvių kalbos nėra, todėl telefonas lieka angliškas.
- Jei ruošimas sustoja, programa pasako, kas nepavyko ir kas parašyta telefono ekrane. Galite bandyti dar kartą arba tęsti pats.

## Kaip naudotis

- **Mygtukai.** Visi abiejų telefonų mygtukai turi pavadinimus. Yra trys būdai: paliesti dukart, rasti pirštu ir pakelti, spausti iškart palietus. Juos keičia mygtukas „Klaviatūros veikimas“. Ilgas paspaudimas ir laikymas yra „VoiceOver“ veiksmai: braukite aukštyn arba žemyn.
- **Ekranas.** Kol „Mobile Speak“ nekalba, telefono ekraną skaito pati programa.
- **Garsas.** Jei „VoiceOver“ pritildo telefoną, „VoiceOver“ nustatymuose išjunkite garso slopinimą.
- **Uždarymas.** Pasirinkite „Išjungti ir įrašyti“. Išėjus iš programos telefonas irgi įrašomas. Kad telefoną įjungtumėte iš naujo, programą reikia atidaryti iš naujo.
- **Kopija.** Prieš kiekvieną įjungimą padaroma telefono atminties kopija, kurią galima atkurti.

Daugiau parašyta programoje, skiltyje „Pagalba“.

## Pirminis kodas ir licencijos

Emuliatorius yra QEMU 9.2.4 su pakeitimais. Visos programos pirminis kodas yra šioje saugykloje, jai taikoma GPL-2.0. Licencijos yra aplanke [ios/Licenses](../ios/Licenses) ir pačioje programoje. Programos nesukūrė ir nepatvirtino nei Nokia, nei „Code Factory“, nei „Apple“.
