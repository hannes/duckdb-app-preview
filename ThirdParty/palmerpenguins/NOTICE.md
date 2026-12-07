# Palmer penguins

The sample data of the app's start page ("Try it with the Palmer penguins"): size
measurements of 344 adult penguins of three species (Adélie, Chinstrap, Gentoo) on three
islands of the Palmer Archipelago, Antarctica, 2007 to 2009, collected by Dr. Kristen Gorman
and the Palmer Station Antarctica LTER.

Two tables, made by `scripts/build-demo-data.sh` from the files of the `palmerpenguins`
R package, version 0.1.0 (https://github.com/allisonhorst/palmerpenguins, commit
e5bfd5f2c7da95b0823e9501b9013eb2ef124fa7), which the script fetches and checks against
pinned SHA-256 sums:

- `penguins.parquet` from `inst/extdata/penguins.csv`: 344 rows, 8 columns, as they are.
- `penguins_raw.parquet` from `inst/extdata/penguins_raw.csv`: 344 rows, 17 columns; the
  values as they are, the columns' names in lower case with underscores
  ("Culmen Length (mm)" is `culmen_length_mm`).

## Licence

CC0 1.0 Universal (public domain dedication). The package's README: "Data are available by
CC-0 license in accordance with the Palmer Station LTER Data Policy and the LTER Data Access
Policy for Type I data." Its DESCRIPTION says `License: CC0`, and its LICENSE.md is the text
of CC0 1.0. No attribution is required; the authors ask for these citations, and they are
given gladly.

## Citations

Horst AM, Hill AP, Gorman KB (2020). palmerpenguins: Palmer Archipelago (Antarctica) penguin
data. R package version 0.1.0. https://allisonhorst.github.io/palmerpenguins/
doi:10.5281/zenodo.3960218

Gorman KB, Williams TD, Fraser WR (2014). Ecological sexual dimorphism and environmental
variability within a community of Antarctic penguins (genus Pygoscelis). PLoS ONE 9(3):
e90081. https://doi.org/10.1371/journal.pone.0090081

Data: Palmer Station Antarctica LTER and K. Gorman, 2020. Structural size measurements and
isotopic signatures of foraging among adult male and female Adélie
(https://doi.org/10.6073/pasta/98b16d7d563f265cb52372c8ca99e60f), Gentoo
(https://doi.org/10.6073/pasta/7fca67fb28d56ee2ffa3d9370ebda689) and Chinstrap
(https://doi.org/10.6073/pasta/c14dfcfada8ea13a17536e73eb6fbe9e) penguins nesting along the
Palmer Archipelago near Palmer Station, 2007-2009. Environmental Data Initiative.
