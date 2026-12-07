# Asking questions

In Ask you type a question about your data and get an answer with the numbers behind it. The answer is written by a model that runs on this Mac ([The local model](help:model)); the numbers come from DuckDB, which runs the statements the model writes. Your data and your questions stay on this Mac ([Privacy and security](help:privacy)).

## How a question is answered {#how}

Type into the field at the bottom and press Return. The model looks at your tables and files, writes SQL, DuckDB runs it, and the model reads what came back. It may do this several times before it answers.

While it works, a line over the field says what it is doing, with a {{ui:Cancel}} button; Esc does the same. A cancelled answer says so and stays in the conversation.

Each answer has a **query log**: a line that opens to show every statement that was run, with what came back. Read it when a number surprises you. {{menu:View > Hide Query Log in Ask}} folds the logs of all answers to one line each.

Where an answer shows a result, the table is DuckDB's, not the model's. Over it are {{ui:Copy}}, which copies the statement, and {{ui:Open in SQL Editor}}, which puts the statement into a new query tab and runs nothing. Under it, {{ui:Columns}} shows statistics of each column and {{ui:Chart}} draws the result ([Charts](help:charts)).

The model can also write a small table of its own into its text, for example to compare two results. Such a table is plain, without buttons. Right-click it for {{ui:Copy Table}}, which copies it so that a spreadsheet takes it as cells.

## What makes a good question {#good-questions}

- Give it data first: open or drop a file, a folder or a database ([Your files](help:files)). Without data you can still ask how something works in DuckDB.
- Ask one thing at a time, and name the columns or tables you mean if you know them.
- Say how you want the answer: "per month", "the ten largest", "as a chart".
- If an answer is wrong, say what is wrong in the next question. The model sees the conversation so far.
- The pencil beside a question puts it back into the field. Asking again replaces that answer and the ones after it; {{ui:Keep as It Is}} leaves everything as it was.

Under the last answer are up to three questions to go on with. A click asks one.

A local model is smaller than the models of online services. It gets things wrong more often, most of all with questions that need many steps. The query log shows what it did.

## Several conversations {#conversations}

{{ui:New Conversation}} ({{key:File > New Tab}}) starts a conversation beside the one you have. With more than one, a strip of tabs appears above them. A tab is named after its first question; double-click it to rename it.

One model serves every conversation and every window, one question at a time. A conversation that has to wait says so.

Conversations come back when you open the app again, with their answers ([Settings](help:settings#general)). {{ui:Reopen Closed Conversation}} in the File menu brings back the one you closed last.

## Asking while it is working {#queue}

You do not have to wait. What you send while an answer is being written is listed over the field under {{ui:Next, when DuckDB is ready}}, and is asked as one question when the answer is finished. The x beside an item takes it out.

If you cancel the answer, the list is kept but not sent: it then says {{ui:Not sent}} and has a {{ui:Send}} button.

## Changes to your data {#changes}

The model only reads. DuckDB runs every statement the model writes in a way that cannot change anything.

When you ask for a change (a new table, an update, writing a file), the model writes the statement and the app shows it in a box that says {{says:DuckDB proposes a change. Nothing has been run.}} Read it. {{ui:Run This}} runs it; {{ui:Dismiss}} does not. Nothing changes until you press {{ui:Run This}}, and Return does not press it for you.

## When it stops {#limits}

A question gets up to {{ask.seconds}} seconds, and a single statement of the model up to {{ask.statement-seconds}} seconds. There is also a limit to the number of steps. When the model reaches a limit it answers with what it has, and the answer ends with why it stopped, for example "Stopped after {{ask.seconds}} seconds."

If you see {{says:This got too long for the model to keep in mind. Start a new conversation, or ask about less at once.}}, do that: a long conversation with large results fills what the model can hold.

More in [When something is wrong](help:troubleshooting#slow).
