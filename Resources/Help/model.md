# The local model

Ask is answered by a language model that runs on this Mac. The model is a file on your disk; a small helper program inside the app loads it and answers over a connection that never leaves this Mac. Nothing you ask and nothing in your data is sent anywhere ([Privacy and security](help:privacy)).

The SQL editor and the terminal need no model.

## Which model {#which}

{{app}} offers {{model.name}}, an open model under the {{model.licence}} licence. It is a download of {{model.download}} and needs about {{model.memory}} of memory while it runs.

It is recommended for a Mac with {{model.minimum}} of memory or more. On a Mac with less, no model is offered on the start page, because the models that fit answer wrongly too often. The list of models still shows {{model.small.name}} ({{model.small.download}}), marked {{says:Below the recommended minimum: expect wrong answers}}.

On a Mac with more memory the start page offers a larger model instead: {{model.larger}}. The list of models shows every model this Mac can run, {{model.name}} among them, with what each needs and a line about how fast it answers. You can download more than one and choose with {{ui:Use}}.

## Getting the model {#download}

The start page of Ask offers the model with a {{ui:Download}} button. {{menu:DuckDB > Models…}} and the Ask pane of Settings show the same list. Nothing is downloaded until you press {{ui:Download}}.

The file comes from {{model.source}} and is checked against its published checksum before it is used. {{ui:Pause}} keeps what has arrived, and {{ui:Resume}} goes on from there, also after the app was quit. {{ui:Cancel Download}} removes what has arrived.

When the download is finished and no other model was chosen, the model is used at once. In the list, {{ui:Use}} chooses among several models.

## Where it is, and removing it {#stored}

Models are kept in `{{model.folder}}`. {{ui:Delete}} in the list removes a model's file. You can download it again later.

## A model file of your own {#import}

{{ui:Import a Model File…}} in the list takes a model in the GGUF format that you have on disk and copies it into the app's folder. How well another model answers is for you to find out.

## Memory and speed {#memory}

The model is loaded when you first ask, which takes a moment, and stays loaded while you use it. After some minutes without a question it is unloaded, and the memory is free again. Quitting the app ends it too.

If the model does not fit beside what else is running, the answer says {{says:The model does not fit into this Mac’s memory right now. Close other apps, or choose a smaller model.}} See [When something is wrong](help:troubleshooting#model).
