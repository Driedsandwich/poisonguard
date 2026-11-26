#!/usr/bin/env node
import { checkRecipient, json, publicError } from './guard.ts';

const [, , command, recipient, extra] = process.argv;
if (command !== 'check' || !recipient || extra !== undefined) {
  const help = command === '-h' || command === '--help';
  (help ? console.log : console.error)('Usage: poisonguard check <address>');
  process.exitCode = help ? 0 : 2;
} else {
  try {
    const result = await checkRecipient(recipient);
    console.log(json(result));
    if (result.decision !== 'no_alert_observed') process.exitCode = 1;
  } catch (error) {
    console.error(publicError(error));
    process.exitCode = 2;
  }
}
