#!/usr/bin/env node
import { checkRecipient, explain, json, publicError } from './guard.ts';

const [, , command, recipient, extra] = process.argv;
if ((command !== 'check' && command !== 'explain') || !recipient || extra !== undefined) {
  const help = command === '-h' || command === '--help';
  (help ? console.log : console.error)('Usage: poisonguard check|explain <address>');
  process.exitCode = help ? 0 : 2;
} else {
  try {
    if (command === 'check') {
      const result = await checkRecipient(recipient);
      console.log(json(result));
      if (result.decision !== 'no_alert_observed') process.exitCode = 1;
    } else {
      console.log(json(await explain(recipient, true)));
    }
  } catch (error) {
    console.error(publicError(error));
    process.exitCode = 2;
  }
}
