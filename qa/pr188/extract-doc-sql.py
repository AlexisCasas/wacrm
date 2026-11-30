# Prints the n-th ```sql block that follows a heading of the ops document, so the documented SQL itself is what gets executed.
import sys
text = open('docs/ops/INKACLICK-CONFIRMED-ORDERS-VISIBILITY-READONLY-20261130.md', encoding='utf-8').read()
section = text[text.index(sys.argv[1]):]
blocks = section.split('```sql\n')[1:]
sys.stdout.write(blocks[int(sys.argv[2])].split('```')[0])
