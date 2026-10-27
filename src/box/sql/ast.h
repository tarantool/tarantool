/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdint.h>

#include "parse_def.h"
#include "salad/stailq.h"

/** Type of parsed statement. */
enum sql_ast_type {
	/** Type of the statement is unknown. */
	SQL_AST_UNKNOWN = 0,

	/** START TRANSACTION statement. */
	SQL_AST_TX_START,
	/** COMMIT statement. */
	SQL_AST_TX_COMMIT,
	/** ROLLBACK statement. */
	SQL_AST_TX_ROLLBACK,
	/** SAVEPOINT statement. */
	SQL_AST_TX_SAVEPOINT_NEW,
	/** RELEASE SAVEPOINT statement. */
	SQL_AST_TX_SAVEPOINT_RELEASE,
	/** ROLLBACK TO SAVEPOINT statement. */
	SQL_AST_TX_SAVEPOINT_ROLLBACK,

	/** SELECT statement. */
	SQL_AST_SELECT,
	/** INSERT statement. */
	SQL_AST_INSERT,
	/** UPDATE statement. */
	SQL_AST_UPDATE,
	/** DELETE statement. */
	SQL_AST_DELETE,
	/** TRUNCATE statement. */
	SQL_AST_TRUNCATE,

	/** CREATE TABLE statement. */
	SQL_AST_CREATE_TABLE,
	/** CREATE VIEW statement. */
	SQL_AST_CREATE_VIEW,
	/** CREATE INDEX statement. */
	SQL_AST_CREATE_INDEX,
	/** CREATE TRIGGER statement. */
	SQL_AST_CREATE_TRIGGER,

	/** DROP TABLE statement. */
	SQL_AST_DROP_TABLE,
	/** DROP VIEW statement. */
	SQL_AST_DROP_VIEW,
	/** DROP INDEX statement. */
	SQL_AST_DROP_INDEX,
	/** DROP TRIGGER statement. */
	SQL_AST_DROP_TRIGGER,

	/** ALTER TABLE RENAME statement. */
	SQL_AST_ALTER_RENAME,
	/** ALTER TABLE ADD COLUMN statement. */
	SQL_AST_ALTER_ADD_COLUMN,
	/** ALTER TABLE ADD CONSTRAINT statement. */
	SQL_AST_ALTER_ADD_CONSTRAINT,
	/** ALTER TABLE DROP CONSTRAINT statement. */
	SQL_AST_ALTER_DROP_CONSTRAINT,

	/** SET SESSION statement. */
	SQL_AST_SET_SESSION,
	/** PRAGMA statement. */
	SQL_AST_PRAGMA,
	/** SHOW CREATE TABLE statement. */
	SQL_AST_SHOW_CREATE_TABLE,

	/** VIEW object definition. */
	SQL_AST_VIEW,
	/** Expression for SQL expression function body. */
	SQL_AST_FUNCTION,
	/** TRIGGER object definition. */
	SQL_AST_TRIGGER,
};

/** Columns and table properties. */
enum ast_property_type {
	/** Property type not set. */
	SQL_AST_PROPERTY_ANY = 0,
	/** Property is CHECK constraint. */
	SQL_AST_PROPERTY_CHECK,
	/** Property is UNIQUE constraint. */
	SQL_AST_PROPERTY_UNIQUE,
	/** Property is PRIMARY KEY constraint. */
	SQL_AST_PROPERTY_PRIMARY_KEY,
	/** Property is FOREIGN KEY constraint. */
	SQL_AST_PROPERTY_FOREIGN_KEY,
	/** Property is column collation. */
	SQL_AST_PROPERTY_COLLATE,
	/** Property is column default value or function. */
	SQL_AST_PROPERTY_DEFAULT,
	/** Property is column NOT NULL constraint. */
	SQL_AST_PROPERTY_NOT_NULL,
	/** Property is column nullability flag. */
	SQL_AST_PROPERTY_NULL,
};

/** Type of member of the union of `struct ast_expr` that holds the operands. */
enum ast_expr_type {
	/** No operands. */
	AST_EXPR_NONE,
	/** Member `val`. */
	AST_EXPR_VAL,
	/** Member `var`. */
	AST_EXPR_VAR,
	/** Member `arg`. */
	AST_EXPR_ARG,
	/** Member `list`. */
	AST_EXPR_LIST,
	/** Member `select`. */
	AST_EXPR_SELECT,
	/** Member `bin`. */
	AST_EXPR_BIN,
	/** Member `cast`. */
	AST_EXPR_CAST,
	/** Member `coll`. */
	AST_EXPR_COLL,
	/** Member `func`. */
	AST_EXPR_FUNC,
	/** Member `in`. */
	AST_EXPR_IN,
	/** Member `between`. */
	AST_EXPR_BETWEEN,
	/** Member `cs`. */
	AST_EXPR_CASE,
	/** Member `getitem`. */
	AST_EXPR_GETITEM,
	/** Member `raise`. */
	AST_EXPR_RAISE,
};

enum ast_explain_type {
	SQL_AST_EXPLAIN_NONE = 0,
	SQL_AST_EXPLAIN_VDBE,
	SQL_AST_EXPLAIN_PLAN,
};

/** List of IDs received from parser. */
struct ast_id_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Element of the IDs list. */
struct ast_id_entry {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/** ID from parser. */
	struct Token id;
};

/** List of sources received from parser. */
struct ast_source_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Element of the sources list, describing one entry of a FROM clause. */
struct ast_source {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/** Name of the table. Not set for subqueries. */
	struct Token name;
	/** Alias of the source, if any. */
	struct Token alias;
	/** Name of the index specified via INDEXED BY, if any. */
	struct Token indexed_by;
	/** SELECT statement of a subquery. */
	struct ast_select *select;
	/** Expression of a join's ON clause. */
	struct ast_expr *join_on;
	/** Column names of a join's USING clause. */
	struct ast_id_list *join_using;
	/** Type of join between this source and the previous one. */
	int join_type;
	/** True if scanning is not allowed for this source. */
	bool disallow_scan;
};

/** Row of a VALUES clause. */
struct ast_row {
	/** Link to the next row. */
	struct stailq_entry link;
	/** Values of the row, NULL if there are none. */
	struct ast_expr_list *values;
};

/** List of rows of a VALUES clause. */
struct ast_row_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Part of a SELECT, which may be compound: a simple SELECT or VALUES. */
struct ast_select_core {
	/** Link to the next part of the SELECT. */
	struct stailq_entry link;
	/** The FROM clause of the part. */
	struct ast_source_list *sources;
	/** Resulting expressions of the part. */
	struct ast_expr_list *columns;
	/** Rows of the part if it is VALUES, NULL otherwise. */
	struct ast_row_list *rows;
	/** GROUP BY clause of the part. */
	struct ast_expr_list *group_by;
	/** WHERE clause of the part. */
	struct ast_expr *where;
	/** HAVING clause of the part. */
	struct ast_expr *having;
	/** Flags of the part. */
	uint32_t flags;
	/** Operator joining the part with the previous one. */
	uint8_t op;
};

/** Structure that describes SELECT, which may be compound. */
struct ast_select {
	/** Parts of the SELECT, from left to right. */
	struct stailq parts;
	/** ORDER BY clause of the SELECT. */
	struct ast_expr_list *order_by;
	/** LIMIT clause of the SELECT. */
	struct ast_expr *limit;
	/** OFFSET clause of the SELECT. */
	struct ast_expr *offset;
	/** WITH clause of the SELECT. */
	struct ast_with_list *with;
};

/** List of WITH clauses received from parser. */
struct ast_with_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Element of the WITH clause list, describing one entry of a WITH clause. */
struct ast_with_entry {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/** Name of the table in the WITH clause. */
	struct Token name;
	/** Column names of the table, if specified explicitly. */
	struct ast_id_list *columns;
	/** SELECT statement of the WITH clause. */
	struct ast_select *select;
};

/** Description of list of expressions. */
struct ast_expr_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Description of a parsed expression. */
struct ast_expr {
	union {
		/** Operand of a unary expression. */
		struct ast_expr *arg;
		/** Elements of a TK_ARRAY, TK_MAP or TK_VECTOR expression. */
		struct ast_expr_list *list;
		/** Subquery of a TK_SELECT or TK_EXISTS expression. */
		struct ast_select *select;
		/**
		 * Text of the token of an expression without operands, e.g.
		 * a literal, an identifier or a bound variable.
		 */
		struct {
			/** Pointer to the text. */
			const char *str;
			/** Length of the text. */
			uint32_t len;
		} val;
		/** Text and number of a bound variable. */
		struct {
			/** Pointer to the text. */
			const char *str;
			/** Length of the text. */
			uint32_t len;
			/** Number, see sql_ast_number_vars(). */
			uint32_t num;
			/** Base of the number, see `Expr.var_base`. */
			uint32_t base;
			/** Link in the list of variables of the statement. */
			struct stailq_entry link;
		} var;
		/** Operands of a binary expression. */
		struct {
			/** Left operand. */
			struct ast_expr *left;
			/** Right operand. */
			struct ast_expr *right;
		} bin;
		/** Operand and type of a TK_CAST expression. */
		struct {
			/** Expression being converted. */
			struct ast_expr *expr;
			/** Target type. */
			enum field_type type;
		} cast;
		/** Operand and collation of a TK_COLLATE expression. */
		struct {
			/** Expression the collation is applied to. */
			struct ast_expr *expr;
			/** Name of the collation. */
			const char *name;
			/** Length of the name. */
			uint32_t name_len;
		} coll;
		/** Name and arguments of a TK_FUNCTION expression. */
		struct {
			/** Name of the function. */
			const char *name;
			/** Length of the name. */
			uint32_t name_len;
			/** True if DISTINCT is specified for the arguments. */
			bool is_distinct;
			/** Arguments, NULL if there are none. */
			struct ast_expr_list *args;
		} func;
		/** Operands of a TK_IN expression. */
		struct {
			/** Expression tested for membership. */
			struct ast_expr *value;
			/** Values to test against, unless it is a subquery. */
			struct ast_expr_list *list;
			/** Subquery, or NULL for a list of values. */
			struct ast_select *select;
		} in;
		/** Operands of a TK_BETWEEN expression. */
		struct {
			/** Expression tested against the range. */
			struct ast_expr *value;
			/** Lower bound of the range. */
			struct ast_expr *lower;
			/** Upper bound of the range. */
			struct ast_expr *upper;
		} between;
		/** Operands of a TK_CASE expression. */
		struct {
			/** Operand of the CASE, or NULL if there is none. */
			struct ast_expr *value;
			/**
			 * WHEN and THEN expressions in pairs, followed by the
			 * ELSE expression, if there is one.
			 */
			struct ast_expr_list *list;
		} cs;
		/** Operand and keys of a TK_GETITEM expression. */
		struct {
			/** Expression the subscript is applied to. */
			struct ast_expr *value;
			/** Keys. */
			struct ast_expr_list *keys;
		} getitem;
		/** Message and action of a TK_RAISE expression. */
		struct {
			/** Message token, or NULL for the IGNORE action. */
			const char *str;
			/** Length of the error message token. */
			uint32_t len;
			/** Conflict resolution action. */
			enum on_conflict_action action;
		} raise;
	};
	/** Type of member of the union that holds the operands. */
	enum ast_expr_type type;
	/** Parser token code identifying the kind of expression. */
	uint8_t op;
	/** Height of the expression tree headed by this node. */
	uint32_t height;
};

/** Element of the expressions list. */
struct ast_expr_list_entry {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/**
	 * Name linked to the expression, if any.
	 * This name can be an alias, a column name in the SET clause of
	 * an UPDATE statement, etc.
	 */
	struct Token name;
	/** The expression itself. */
	struct ast_expr *expr;
	/** Text of the expression, set only for the column list of SELECT. */
	const char *span;
	/** Length of the text of the expression. */
	uint32_t span_len;
	/** Sort order of the entry, used for ORDER BY lists. */
	enum sort_order order;
	/** AUTOINCREMENT feature indicator for primary key columns. */
	bool autoinc;
};

/** Structure that describes INSERT. */
struct ast_insert {
	/** Name of table in INSERT statement. */
	struct Token table;
	/** SELECT that describes data that are inserted. */
	struct ast_select *select;
	/** Column to where data is inserted. */
	struct ast_id_list *columns;
	/** Action on conflict. */
	enum on_conflict_action action;
	/** WITH clause of the INSERT. */
	struct ast_with_list *with;
};

/** The list of names and expressions from SET clause of UPDATE statement. */
struct ast_set_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** UPDATE SET clause single entry. */
struct ast_set_list_entry {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/** Column name. */
	struct Token name;
	/** List of names. */
	struct ast_id_list *ids;
	/** New value expression. */
	struct ast_expr *expr;
};

/** Structure that describes UPDATE. */
struct ast_update {
	/** Name of updated table. */
	struct Token table;
	/** Name of index in INDEXED BY clause. */
	struct Token indexed_by;
	/** UPDATE SET clause. */
	struct ast_set_list *set_list;
	/** WHERE clause. */
	struct ast_expr *where;
	/** Action on conflict. */
	enum on_conflict_action action;
	/** WITH clause of the UPDATE. */
	struct ast_with_list *with;
};

/** Structure that describes DELETE. */
struct ast_delete {
	/** Name of the table from which data is being deleted. */
	struct Token table;
	/** Name of index in INDEXED BY clause. */
	struct Token indexed_by;
	/** WHERE clause. */
	struct ast_expr *where;
	/** WITH clause of the DELETE. */
	struct ast_with_list *with;
};

/** Structure that describes TRUNCATE. */
struct ast_truncate {
	/** Name of table to truncate. */
	struct Token table;
};

/** List of actions of trigger. */
struct ast_trigger_action_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Trigger action. */
struct ast_trigger_action {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	union {
		/** UPDATE action of the trigger. */
		struct ast_update *update;
		/** INSERT action of the trigger. */
		struct ast_insert *insert;
		/** DELETE action of the trigger. */
		struct ast_delete *del;
		/** SELECT action of the trigger. */
		struct ast_select *select;
	};
	/** Type of action. */
	uint8_t op;
};

/** List of table or columns properties received from parser. */
struct ast_property_list {
	/** Head of the list. */
	struct stailq head;
	/** Length of the list. */
	uint32_t len;
};

/** Description of FOREIGN KEY constraint. */
struct ast_foreign_key {
	/** Foreign table of FOREIGN KEY constraint. */
	struct Token foreign_table;
	/** Foreign columns of FOREIGN KEY constraint. */
	struct ast_id_list *foreign_columns;
	/** Local columns of FOREIGN KEY constraint. */
	struct ast_id_list *columns;
};

/** Description of table and column properties. */
struct ast_property {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/** Property name. */
	struct Token name;
	union {
		/** Expression for DEFAULT property and CHECK constraint. */
		struct {
			/** The expression itself. */
			struct ast_expr *expr;
			/** Text of the expression. */
			const char *span;
			/** Length of the text of the expression. */
			uint32_t span_len;
		};
		/** Column list for PRIMARY KEY and UNIQUE table constraint. */
		struct ast_expr_list *columns;
		/** Description of FOREIGN KEY constraint. */
		struct ast_foreign_key foreign_key;
		/** Name of column collate for COLLATE property. */
		struct Token collate;
		/** Column order for column PRIMARY KEY property. */
		enum sort_order order;
		/** Action for NULL property and NOT NULL constraint. */
		enum on_conflict_action action;
	};
	/** Property type. */
	enum ast_property_type type;
};

/** Description of a column. */
struct ast_column {
	/** Link to the next element of the list. */
	struct stailq_entry link;
	/** Column name. */
	struct Token name;
	/** Column properties. */
	struct ast_property_list *properties;
	/** Column field type. */
	enum field_type type;
	/** Flag that shows if column is autoincremented. */
	bool is_autoinc;
};

/** Description of table properties. */
struct ast_table_properties {
	/** Head of the list of columns. */
	struct stailq columns;
	/** Head of the list of constraints. */
	struct stailq constraints;
};

/** Description of a trigger. */
struct ast_trigger {
	/** New trigger name. */
	struct Token name;
	/** Name of table where trigger is created. */
	struct Token table;
	/** WHEN clause of trigger. */
	struct ast_expr *when;
	/** Columns for UPDATE OF event. */
	struct ast_id_list *columns;
	/** Actions list of the trigger. */
	struct ast_trigger_action_list *actions;
	/** Reaction time of the trigger. */
	uint8_t time;
	/** Reaction event of the trigger. */
	uint8_t event;
	/** Flag to distinguish between FOR EACH ROW and FOR EACH STATEMENT. */
	bool is_for_each_row;
};

/** Description of CREATE TABLE statement. */
struct ast_create_table {
	/** Name of new table. */
	struct Token name;
	/** Engine of new table. */
	struct Token engine;
	/** Columns and constraints of new table. */
	struct ast_table_properties *properties;
	/** If TRUE: do not raise an error when the table already exists. */
	bool if_not_exists;
};

/** Description of CREATE VIEW statement. */
struct ast_create_view {
	/** Name of new view. */
	struct Token name;
	/** Column names of the view. */
	struct ast_id_list *columns;
	/** SELECT that view represents. */
	struct ast_select *select;
	/** If TRUE: do not raise an error when the view already exists. */
	bool if_not_exists;
};

/** Description of CREATE INDEX statement. */
struct ast_create_index {
	/** New index name. */
	struct Token name;
	/** Name of table where index is created. */
	struct Token table;
	/** Columns that are parts of the index. */
	struct ast_expr_list *columns;
	/** If TRUE: do not raise an error when the index already exists. */
	bool if_not_exists;
	/** Flag to show if index is unique. */
	bool is_unique;
};

/** Description of CREATE TRIGGER statement. */
struct ast_create_trigger {
	/** New trigger name. */
	struct Token name;
	/** Name of table where trigger is created. */
	struct Token table;
	/** Actions list of the trigger. */
	struct ast_trigger_action_list *actions;
	/** If TRUE: do not raise an error when the trigger already exists. */
	bool if_not_exists;
	/** Flag to distinguish between FOR EACH ROW and FOR EACH STATEMENT. */
	bool is_for_each_row;
};

/** Description of DROP TABLE and DROP VIEW statements. */
struct ast_drop_table {
	/** Table or view name. */
	struct Token name;
	/** If TRUE: do not raise an error when the table or view is missing. */
	bool if_exists;
};

/** Description of DROP INDEX statement. */
struct ast_drop_index {
	/** Index name. */
	struct Token name;
	/** Table name. */
	struct Token table;
	/** If TRUE: do not raise an error when the index is missing. */
	bool if_exists;
};

/** Description of DROP TRIGGER statement. */
struct ast_drop_trigger {
	/** Trigger name. */
	struct Token name;
	/** If TRUE: do not raise an error when the trigger is missing. */
	bool if_exists;
};

/** Description of ALTER TABLE RENAME statement. */
struct ast_alter_rename {
	/** Old name of the table. */
	struct Token old_name;
	/** New name of the table. */
	struct Token new_name;
};

/** Description of ALTER TABLE DROP CONSTRAINT statement. */
struct ast_alter_drop_constraint {
	/** Name of the constraint. */
	struct Token name;
	/** Constraint column name for column constraints. */
	struct Token column;
	/** Name of the table that contains the constraint. */
	struct Token table;
	/** Type of constraint. */
	enum ast_property_type type;
};

/** Description of ALTER TABLE ADD CONSTRAINT statement. */
struct ast_alter_add_constraint {
	/** Name of table where constraint is created. */
	struct Token table;
	/** Description of the constraint. */
	struct ast_property *con;
};

/** Description of ALTER TABLE ADD COLUMN statement. */
struct ast_alter_add_column {
	/** Name of table where column is created. */
	struct Token table;
	/** Description of the column. */
	struct ast_column *col;
};

/** Description of SET SESSION statement. */
struct ast_set_session {
	/** Name of session option. */
	struct Token name;
	/** Value of session option. */
	struct ast_expr *value;
};

/** Description of PRAGMA statement. */
struct ast_pragma {
	/** Name of pragma. */
	struct Token name;
	/** First argument of pragma. */
	struct Token table_name;
	/** Second argument of pragma. */
	struct Token index_name;
};

/** A structure describing the AST of the parsed SQL statement. */
struct sql_ast {
	/** Parsed statement type. */
	enum sql_ast_type type;
	/** Explain type of parsed statement. */
	enum ast_explain_type explain;
	/** Bound variables of the statement in the order of the query text. */
	struct stailq vars;
	/** Definition of the statement. */
	union {
		/** Name of the savepoint. */
		struct Token savepoint;
		/** SELECT statement or SELECT of VIEW. */
		struct ast_select *select;
		/** INSERT statement. */
		struct ast_insert *insert;
		/** UPDATE statement. */
		struct ast_update *update;
		/** DELETE statement. */
		struct ast_delete *del;
		/** TRUNCATE statement. */
		struct ast_truncate truncate;
		/** CREATE TABLE statement. */
		struct ast_create_table create_table;
		/** CREATE VIEW statement. */
		struct ast_create_view create_view;
		/** CREATE INDEX statement. */
		struct ast_create_index create_index;
		/** CREATE TRIGGER statement. */
		struct ast_create_trigger create_trigger;
		/** DROP TABLE and DROP VIEW statements. */
		struct ast_drop_table drop_table;
		/** DROP TRIGGER statement. */
		struct ast_drop_trigger drop_trigger;
		/** DROP INDEX statement. */
		struct ast_drop_index drop_index;
		/** ALTER TABLE RENAME statement. */
		struct ast_alter_rename alter_rename;
		/** ALTER TABLE ADD COLUMN statement. */
		struct ast_alter_add_column alter_add_column;
		/** ALTER TABLE ADD CONSTRAINT statement. */
		struct ast_alter_add_constraint alter_add_constraint;
		/** ALTER TABLE DROP CONSTRAINT statement. */
		struct ast_alter_drop_constraint alter_drop_constraint;
		/** SET SESSION statement. */
		struct ast_set_session set_session;
		/** PRAGMA statement. */
		struct ast_pragma pragma;
		/** SHOW CREATE TABLE statement. */
		struct Token show_create_table;
		/** Expression for SQL expression function body. */
		struct ast_expr *expr;
		/** Definition of a trigger. */
		struct ast_trigger trigger;
	};
};

/** Append an ID to ID list. */
struct ast_id_list *
ast_id_list_append(struct region *region, struct ast_id_list *list,
		   const struct Token *id);

/** Convert `struct ast_id_list` to `struct IdList`. */
struct IdList *
id_list_from_ast(struct ast_id_list *list);

/** Allocate a new, zero-initialized source. */
struct ast_source *
ast_source_new(struct region *region);

/** Append a source to the sources list, creating the list if needed. */
struct ast_source_list *
ast_source_list_append(struct region *region, struct ast_source_list *list,
		       struct ast_source *src);

/**
 * Convert `struct ast_source_list` to `struct SrcList`.
 *
 * Return NULL on error or if `list == NULL`.
 */
struct SrcList *
src_list_from_ast(struct Parse *parser, struct ast_source_list *list);

/** Create new empty part of a SELECT. */
struct ast_select_core *
ast_select_core_new(struct region *region);

/** Create new SELECT consisting of the given part. */
struct ast_select *
ast_select_new(struct region *region, struct ast_select_core *core);

/** Return the first part of the SELECT. */
static inline struct ast_select_core *
ast_select_first(struct ast_select *select)
{
	return stailq_first_entry(&select->parts, struct ast_select_core, link);
}

/** Return the last part of the SELECT. */
static inline struct ast_select_core *
ast_select_last(struct ast_select *select)
{
	return stailq_last_entry(&select->parts, struct ast_select_core, link);
}

/** Append the part to the SELECT, joining it with the given operator. */
void
ast_select_append(struct ast_select *select, struct ast_select_core *core,
		  uint8_t op);

/** Append a row to the list of rows of VALUES, creating the list if needed. */
struct ast_row_list *
ast_row_list_append(struct region *region, struct ast_row_list *list,
		    struct ast_expr_list *values);

/**
 * Build `struct Select` object from `struct ast_select` object.
 *
 * Return NULL on error or if `select == NULL`.
 */
struct Select *
select_from_ast(struct Parse *parser, struct ast_select *select);

/**
 * Append a WITH clause to the WITH clause list, creating the list if needed.
 */
struct ast_with_list *
ast_with_list_append(struct region *region, struct ast_with_list *list,
		     const struct Token *name, struct ast_id_list *columns,
		     struct ast_select *select);

/**
 * Convert `struct ast_with_list` to `struct With`.
 *
 * Return NULL on error or if `list == NULL`.
 */
struct With *
with_from_ast(struct Parse *parser, struct ast_with_list *list);

/** Create an expression without operands from the text of a token. */
struct ast_expr *
ast_expr_new_leaf(struct region *region, uint8_t op, const char *str,
		  uint32_t len);

/**
 * Create an expression for a bind variable and append it to the list of the
 * variables of the parsed statement.
 */
struct ast_expr *
ast_expr_new_var(struct sql_parser_context *ctx, uint8_t op, const char *str,
		 uint32_t len);

/** Create an asterisk expression of the column list of SELECT. */
struct ast_expr *
ast_expr_new_asterisk(struct region *region);

/** Create an expression with a single operand. */
struct ast_expr *
ast_expr_new_unary(struct region *region, uint8_t op, struct ast_expr *operand);

/** Create an expression with two operands. */
struct ast_expr *
ast_expr_new_binary(struct region *region, uint8_t op, struct ast_expr *left,
		    struct ast_expr *right);

/** Create a TK_ARRAY, TK_MAP or TK_VECTOR expression. */
struct ast_expr *
ast_expr_new_list(struct region *region, uint8_t op,
		  struct ast_expr_list *list);

/** Create a TK_SELECT or TK_EXISTS expression. */
struct ast_expr *
ast_expr_new_select(struct region *region, uint8_t op,
		    struct ast_select *select);

/** Create a CAST expression. */
struct ast_expr *
ast_expr_new_cast(struct region *region, struct ast_expr *operand,
		  enum field_type type);

/** Create a COLLATE expression. */
struct ast_expr *
ast_expr_new_collate(struct region *region, struct ast_expr *operand,
		     const struct Token *name);

/** Create a function call expression. */
struct ast_expr *
ast_expr_new_function(struct region *region, const struct Token *name,
		      bool is_distinct, struct ast_expr_list *args);

/**
 * Create an IN expression. Either the list of values or the subquery is
 * given, or none of them for an empty list of values.
 */
struct ast_expr *
ast_expr_new_in(struct region *region, struct ast_expr *value,
		struct ast_expr_list *list, struct ast_select *select);

/** Create a BETWEEN expression. */
struct ast_expr *
ast_expr_new_between(struct region *region, struct ast_expr *value,
		     struct ast_expr *lower, struct ast_expr *upper);

/** Create a CASE expression. The value is NULL if there is no operand. */
struct ast_expr *
ast_expr_new_case(struct region *region, struct ast_expr *value,
		  struct ast_expr_list *list);

/** Create a subscript expression. */
struct ast_expr *
ast_expr_new_getitem(struct region *region, struct ast_expr *value,
		     struct ast_expr_list *keys);

/** Create a RAISE expression. The message is NULL for the IGNORE action. */
struct ast_expr *
ast_expr_new_raise(struct region *region, const struct Token *message,
		   enum on_conflict_action action);

/** Append an expression to the expressions list, creating it if needed. */
struct ast_expr_list *
ast_expr_list_append(struct region *region, struct ast_expr_list *list,
		     struct ast_expr *expr);

/** Set the name of the last expression appended to the list. */
void
ast_expr_list_set_name(struct ast_expr_list *list, struct Token *name);

/**
 * Set the text of the last expression appended to the list. The text spans
 * from `start` to `end`, not including `end`.
 */
void
ast_expr_list_set_span(struct ast_expr_list *list, const char *start,
		       const char *end);

/** Set the sort order of the last expression appended to the list. */
void
ast_expr_list_set_order(struct ast_expr_list *list, enum sort_order order);

/** Set the `autoinc` flag of the last expression appended to the list. */
void
ast_expr_list_set_autoinc(struct ast_expr_list *list, bool autoinc);

/**
 * Convert `struct ast_expr` to `struct Expr`.
 *
 * Return NULL on error or if `expr == NULL`.
 */
struct Expr *
expr_from_ast(struct Parse *parser, struct ast_expr *expr);

/**
 * Convert `struct ast_expr_list` to `struct ExprList`.
 *
 * Return NULL on error or if `list == NULL`.
 */
struct ExprList *
expr_list_from_ast(struct Parse *parser, struct ast_expr_list *list);

/**
 * Convert `struct ast_id_list` to `struct ExprList` of column names.
 *
 * Return NULL on error or if `list == NULL`.
 */
struct ExprList *
expr_list_from_ids(struct Parse *parser, struct ast_id_list *list);

/**
 * Convert `struct ast_set_list` to `struct ExprList`.
 *
 * Return NULL on error.
 */
struct ExprList *
expr_list_from_set_list(struct Parse *parser, struct ast_set_list *list);

/** Create new empty INSERT structure. */
struct ast_insert *
ast_insert_new(struct region *region);

/**
 * Append a SET expression to the SET expressions list, creating it if needed.
 */
struct ast_set_list *
ast_set_list_append_expr(struct region *region, struct ast_set_list *list,
			 struct Token *name, struct ast_expr *expr);

/**
 * Append a SET vector expression to the SET expressions list,
 * creating it if needed.
 */
struct ast_set_list *
ast_set_list_append_vector(struct region *region, struct ast_set_list *list,
			   struct ast_id_list *ids, struct ast_expr *expr);

/** Create new empty UPDATE structure. */
struct ast_update *
ast_update_new(struct region *region);

/** Create new empty DELETE structure. */
struct ast_delete *
ast_delete_new(struct region *region);

/** Append a trigger action to trigger action list. */
struct ast_trigger_action_list *
ast_trigger_action_list_append(struct region *region,
			       struct ast_trigger_action_list *list,
			       struct ast_trigger_action *action);

/** Create new empty TRIGGER ACTION structure. */
struct ast_trigger_action *
ast_trigger_action_new(struct region *region);

/** Create new empty structure of table or column property. */
struct ast_property *
ast_property_new(struct region *region);

/** Append a property to property list. */
struct ast_property_list *
ast_property_list_append(struct region *region, struct ast_property_list *list,
			 struct ast_property *property);

/** Create new empty structure of column. */
struct ast_column *
ast_column_new(struct region *region);

/** Create new empty structure of table properties. */
struct ast_table_properties *
ast_table_properties_new(struct region *region);

/** Append a column to table properties. */
struct ast_table_properties *
ast_table_properties_append_column(struct ast_table_properties *properties,
				   struct ast_column *column);

/** Append a constraint to table properties. */
struct ast_table_properties *
ast_table_properties_append_constraint(struct ast_table_properties *properties,
				       struct ast_property *constraint);

/**
 * Convert `struct ast_trigger` to `struct sql_trigger`.
 *
 * Return NULL on error.
 */
struct sql_trigger *
sql_trigger_from_ast(struct Parse *parser, struct ast_trigger *def);

/** Create new empty structure of AST. */
struct sql_ast *
sql_ast_new(struct region *region);

/**
 * Number the bound variables of the statement in the order of the query text
 * and save the numbers in the AST. The largest number and the mapping between
 * the names and numbers of the variables are saved in the parser.
 *
 * Return 0 on success, -1 on error.
 */
int
sql_ast_number_vars(struct Parse *parser, struct sql_ast *ast);
