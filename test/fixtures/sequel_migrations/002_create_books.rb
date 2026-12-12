# The old app's second Sequel migration: a foreign key, a unique index and a trigger.
Sequel.migration do
  up do
    create_table(:books) do
      primary_key :id
      foreign_key :author_id, :authors, null: false, on_delete: :cascade
      String :title, null: false
      File :cover
      Integer :price_cents
      index [:author_id, :title], unique: true
    end
    run "CREATE TRIGGER books_count AFTER INSERT ON books BEGIN " \
        "UPDATE authors SET book_count = book_count + 1 WHERE id = NEW.author_id; END"
  end
end
