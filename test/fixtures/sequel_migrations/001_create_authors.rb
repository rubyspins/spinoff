# The old app's first Sequel migration (a test fixture; Spinoff never loads Sequel).
Sequel.migration do
  change do
    create_table(:authors) do
      primary_key :id
      String :name, null: false
      String :bio
      Integer :book_count, null: false, default: 0
    end
  end
end
